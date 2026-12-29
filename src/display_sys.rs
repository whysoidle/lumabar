//! Low-level macOS display control syscalls & FFI:
//! - CoreGraphics display enumeration, modes (HiDPI / Refresh Rate), Gamma LUT
//! - DisplayServices built-in Apple brightness
//! - Apple Silicon DDC/CI over IOAVService (I2C)
//! - Power source detection (Battery vs AC)

use std::collections::HashMap;
use std::ffi::{CStr, CString, c_char, c_void};
use std::ptr;
use std::sync::OnceLock;
use std::thread;
use std::time::Duration;

use crate::config::DisplayModeSpec;
use crate::i18n::tr;

pub type CGDirectDisplayID = u32;
pub type CGError = i32;
pub type CFTypeRef = *const c_void;
pub type CFAllocatorRef = *const c_void;
pub type CFStringRef = *const c_void;
pub type CFUUIDRef = *const c_void;
pub type CFDictionaryRef = *const c_void;
pub type CFArrayRef = *const c_void;
pub type CFDataRef = *const c_void;
pub type CFNumberRef = *const c_void;
pub type CGDisplayModeRef = *const c_void;
pub type CGDisplayConfigRef = *mut c_void;

const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
const K_CF_NUMBER_SINT32_TYPE: i32 = 3;
const K_CG_CONFIGURE_PERMANENTLY: u32 = 2;
const K_IO_REGISTRY_ITERATE_RECURSIVELY: u32 = 0x0000_0001;
const K_IO_REGISTRY_ITERATE_PARENTS: u32 = 0x0000_0002;
const RTLD_LAZY: i32 = 0x1;
const RTLD_DEFAULT: *mut c_void = (-2isize) as *mut c_void;

pub const VCP_BRIGHTNESS: u8 = 0x10;
pub const VCP_CONTRAST: u8 = 0x12;
pub const VCP_GAIN_RED: u8 = 0x16;
pub const VCP_GAIN_GREEN: u8 = 0x18;
pub const VCP_GAIN_BLUE: u8 = 0x1A;
pub const VCP_INPUT_SOURCE: u8 = 0x60;
pub const VCP_VOLUME: u8 = 0x62;
pub const VCP_POWER_MODE: u8 = 0xD6;

#[repr(C)]
#[derive(Copy, Clone, Debug, Default)]
pub struct CGPoint {
    pub x: f64,
    pub y: f64,
}

#[repr(C)]
#[derive(Copy, Clone, Debug, Default)]
pub struct CGSize {
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Copy, Clone, Debug, Default)]
pub struct CGRect {
    pub origin: CGPoint,
    pub size: CGSize,
}

#[derive(Clone, Debug)]
pub struct DisplayModeInfo {
    pub mode_id: i32,
    pub width: u32,
    pub height: u32,
    pub refresh_rate: u32,
    pub hidpi: bool,
    pub is_current: bool,
}

impl DisplayModeInfo {
    pub fn to_spec(&self) -> DisplayModeSpec {
        DisplayModeSpec {
            width: self.width,
            height: self.height,
            refresh_rate: self.refresh_rate,
            hidpi: self.hidpi,
            bits_per_sample: 10,
        }
    }

    pub fn label(&self) -> String {
        let dpi = if self.hidpi { " HiDPI" } else { "" };
        if self.refresh_rate > 0 {
            format!("{}×{} @ {}Hz{}", self.width, self.height, self.refresh_rate, dpi)
        } else {
            format!("{}×{}{}", self.width, self.height, dpi)
        }
    }
}

#[derive(Clone, Debug)]
pub struct PhysicalDisplay {
    pub display_id: CGDirectDisplayID,
    pub uuid: String,
    pub name: String,
    pub is_builtin: bool,
    pub is_main: bool,
    pub vendor: u32,
    pub model: u32,
    pub bounds: CGRect,
    pub current_mode: DisplayModeInfo,
    pub modes: Vec<DisplayModeInfo>,
    pub ddc_available: bool,
    pub supports_hdr: bool,
    pub hdr_enabled: bool,
    pub rotation: i32,
}

#[derive(Clone, Copy, Debug)]
pub struct DdcValue {
    pub current: u16,
    pub max: u16,
}

impl DdcValue {
    pub fn normalized(&self) -> f32 {
        if self.max == 0 {
            0.0
        } else {
            (self.current as f32 / self.max as f32).clamp(0.0, 1.0)
        }
    }
}

unsafe extern "C" {
    fn dlopen(path: *const c_char, mode: i32) -> *mut c_void;
    fn dlsym(handle: *mut c_void, symbol: *const c_char) -> *mut c_void;

    // CoreFoundation
    static kCFBooleanTrue: CFTypeRef;
    static kCFTypeDictionaryKeyCallBacks: c_void;
    static kCFTypeDictionaryValueCallBacks: c_void;

    fn CFRelease(cf: CFTypeRef);
    fn CFStringCreateWithCString(
        alloc: CFAllocatorRef,
        c_str: *const c_char,
        encoding: u32,
    ) -> CFStringRef;
    fn CFStringGetCString(
        the_string: CFStringRef,
        buffer: *mut c_char,
        buffer_size: isize,
        encoding: u32,
    ) -> bool;
    fn CFStringGetLength(the_string: CFStringRef) -> isize;
    fn CFStringGetTypeID() -> usize;
    fn CFDictionaryGetTypeID() -> usize;
    fn CFNumberGetTypeID() -> usize;
    fn CFDataGetTypeID() -> usize;
    fn CFGetTypeID(cf: CFTypeRef) -> usize;
    fn CFUUIDCreateString(alloc: CFAllocatorRef, uuid: CFUUIDRef) -> CFStringRef;
    fn CFDictionaryCreate(
        allocator: CFAllocatorRef,
        keys: *const *const c_void,
        values: *const *const c_void,
        num_values: isize,
        key_callbacks: *const c_void,
        value_callbacks: *const c_void,
    ) -> CFDictionaryRef;
    fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: *const c_void) -> *const c_void;
    fn CFDictionaryGetCount(the_dict: CFDictionaryRef) -> isize;
    fn CFDictionaryGetKeysAndValues(
        the_dict: CFDictionaryRef,
        keys: *mut *const c_void,
        values: *mut *const c_void,
    );
    fn CFArrayGetCount(the_array: CFArrayRef) -> isize;
    fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: isize) -> *const c_void;
    fn CFNumberGetValue(number: CFNumberRef, the_type: i32, value_ptr: *mut c_void) -> bool;
    fn CFDataGetLength(the_data: CFDataRef) -> isize;
    fn CFDataGetBytePtr(the_data: CFDataRef) -> *const u8;

    // CoreGraphics
    static kCGDisplayShowDuplicateLowResolutionModes: CFStringRef;

    fn CGGetOnlineDisplayList(
        max_displays: u32,
        online_displays: *mut CGDirectDisplayID,
        display_count: *mut u32,
    ) -> CGError;
    fn CGDisplayIsBuiltin(display: CGDirectDisplayID) -> u32;
    fn CGDisplayIsMain(display: CGDirectDisplayID) -> u32;
    fn CGDisplayIsActive(display: CGDirectDisplayID) -> u32;
    fn CGDisplayVendorNumber(display: CGDirectDisplayID) -> u32;
    fn CGDisplayModelNumber(display: CGDirectDisplayID) -> u32;
    fn CGDisplaySerialNumber(display: CGDirectDisplayID) -> u32;
    fn CGDisplayBounds(display: CGDirectDisplayID) -> CGRect;
    fn CGDisplayRotation(display: CGDirectDisplayID) -> f64;
    fn CGDisplayPixelsWide(display: CGDirectDisplayID) -> usize;
    fn CGDisplayPixelsHigh(display: CGDirectDisplayID) -> usize;

    fn CGDisplayCopyAllDisplayModes(
        display: CGDirectDisplayID,
        options: CFDictionaryRef,
    ) -> CFArrayRef;
    fn CGDisplayCopyDisplayMode(display: CGDirectDisplayID) -> CGDisplayModeRef;
    fn CGDisplayModeRelease(mode: CGDisplayModeRef);
    fn CGDisplayModeGetWidth(mode: CGDisplayModeRef) -> usize;
    fn CGDisplayModeGetHeight(mode: CGDisplayModeRef) -> usize;
    fn CGDisplayModeGetPixelWidth(mode: CGDisplayModeRef) -> usize;
    fn CGDisplayModeGetPixelHeight(mode: CGDisplayModeRef) -> usize;
    fn CGDisplayModeGetRefreshRate(mode: CGDisplayModeRef) -> f64;
    fn CGDisplayModeGetIODisplayModeID(mode: CGDisplayModeRef) -> i32;
    fn CGDisplayModeIsUsableForDesktopGUI(mode: CGDisplayModeRef) -> bool;

    fn CGBeginDisplayConfiguration(config: *mut CGDisplayConfigRef) -> CGError;
    fn CGConfigureDisplayWithDisplayMode(
        config: CGDisplayConfigRef,
        display: CGDirectDisplayID,
        mode: CGDisplayModeRef,
        options: CFDictionaryRef,
    ) -> CGError;
    fn CGConfigureDisplayOrigin(
        config: CGDisplayConfigRef,
        display: CGDirectDisplayID,
        x: i32,
        y: i32,
    ) -> CGError;
    fn CGCompleteDisplayConfiguration(config: CGDisplayConfigRef, option: u32) -> CGError;
    fn CGCancelDisplayConfiguration(config: CGDisplayConfigRef) -> CGError;

    fn CGSetDisplayTransferByTable(
        display: CGDirectDisplayID,
        table_size: u32,
        red_table: *const f32,
        green_table: *const f32,
        blue_table: *const f32,
    ) -> CGError;
    fn CGSetDisplayTransferByFormula(
        display: CGDirectDisplayID,
        red_min: f32,
        red_max: f32,
        red_gamma: f32,
        green_min: f32,
        green_max: f32,
        green_gamma: f32,
        blue_min: f32,
        blue_max: f32,
        blue_gamma: f32,
    ) -> CGError;

    // IOKit
    fn IOServiceMatching(name: *const c_char) -> CFDictionaryRef;
    fn IOServiceGetMatchingServices(
        main_port: u32,
        matching: CFDictionaryRef,
        existing: *mut u32,
    ) -> i32;
    fn IOIteratorNext(iterator: u32) -> u32;
    fn IOObjectRelease(object: u32) -> i32;
    fn IORegistryEntryCreateCFProperty(
        entry: u32,
        key: CFStringRef,
        allocator: CFAllocatorRef,
        options: u32,
    ) -> CFTypeRef;
    fn IORegistryEntrySearchCFProperty(
        entry: u32,
        plane: *const c_char,
        key: CFStringRef,
        allocator: CFAllocatorRef,
        options: u32,
    ) -> CFTypeRef;

    // Power Sources (IOKit)
    fn IOPSCopyPowerSourcesInfo() -> CFTypeRef;
    fn IOPSGetProvidingPowerSourceType(snapshot: CFTypeRef) -> CFStringRef;
}

// ============================================================================
// Dynamically loaded private / semi-private macOS symbols
// ============================================================================

type FnDisplayServicesGetBrightness = unsafe extern "C" fn(CGDirectDisplayID, *mut f32) -> i32;
type FnDisplayServicesSetBrightness = unsafe extern "C" fn(CGDirectDisplayID, f32) -> i32;
type FnCoreDisplayCreateInfoDict = unsafe extern "C" fn(CGDirectDisplayID) -> CFDictionaryRef;
type FnCGDisplayCreateUUID = unsafe extern "C" fn(CGDirectDisplayID) -> CFUUIDRef;
type FnIOAVServiceCreateWithService = unsafe extern "C" fn(CFAllocatorRef, u32) -> CFTypeRef;
type FnIOAVServiceWriteI2C =
    unsafe extern "C" fn(CFTypeRef, u32, u32, *mut c_void, u32) -> i32;
type FnIOAVServiceReadI2C =
    unsafe extern "C" fn(CFTypeRef, u32, u32, *mut c_void, u32) -> i32;
type FnDisplaySupportsHDR = unsafe extern "C" fn(CGDirectDisplayID) -> bool;
type FnDisplayIsHDREnabled = unsafe extern "C" fn(CGDirectDisplayID) -> bool;
type FnDisplaySetHDREnabled = unsafe extern "C" fn(CGDirectDisplayID, bool) -> i32;
type FnSetDisplayRotation = unsafe extern "C" fn(CGDirectDisplayID, i32) -> i32;

struct DynApis {
    ds_get_brightness: Option<FnDisplayServicesGetBrightness>,
    ds_set_brightness: Option<FnDisplayServicesSetBrightness>,
    core_display_info: Option<FnCoreDisplayCreateInfoDict>,
    cg_display_uuid: Option<FnCGDisplayCreateUUID>,
    av_create_with_service: Option<FnIOAVServiceCreateWithService>,
    av_write_i2c: Option<FnIOAVServiceWriteI2C>,
    av_read_i2c: Option<FnIOAVServiceReadI2C>,
    hdr_supports: Option<FnDisplaySupportsHDR>,
    hdr_is_enabled: Option<FnDisplayIsHDREnabled>,
    hdr_set_enabled: Option<FnDisplaySetHDREnabled>,
    set_rotation: Option<FnSetDisplayRotation>,
}

unsafe impl Send for DynApis {}
unsafe impl Sync for DynApis {}

static DYN_APIS: OnceLock<DynApis> = OnceLock::new();

fn load_sym<T>(handle: *mut c_void, name: &str) -> Option<T> {
    if handle.is_null() {
        return None;
    }
    let cname = CString::new(name).ok()?;
    let ptr = unsafe { dlsym(handle, cname.as_ptr()) };
    if ptr.is_null() {
        None
    } else {
        Some(unsafe { std::mem::transmute_copy(&ptr) })
    }
}

fn apis() -> &'static DynApis {
    DYN_APIS.get_or_init(|| unsafe {
        let ds_path = CString::new(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        )
        .unwrap();
        let ds_handle = dlopen(ds_path.as_ptr(), RTLD_LAZY);

        let cd_path = CString::new(
            "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
        )
        .unwrap();
        let cd_handle = dlopen(cd_path.as_ptr(), RTLD_LAZY);

        let cs_path = CString::new(
            "/System/Library/Frameworks/ColorSync.framework/ColorSync",
        )
        .unwrap();
        let cs_handle = dlopen(cs_path.as_ptr(), RTLD_LAZY);

        let iokit_path =
            CString::new("/System/Library/Frameworks/IOKit.framework/IOKit").unwrap();
        let iokit_handle = dlopen(iokit_path.as_ptr(), RTLD_LAZY);

        let sl_path = CString::new(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
        )
        .unwrap();
        let sl_handle = dlopen(sl_path.as_ptr(), RTLD_LAZY);

        let cg_display_uuid = load_sym(RTLD_DEFAULT, "CGDisplayCreateUUIDFromDisplayID")
            .or_else(|| load_sym(cs_handle, "CGDisplayCreateUUIDFromDisplayID"));

        DynApis {
            ds_get_brightness: load_sym(ds_handle, "DisplayServicesGetBrightness"),
            ds_set_brightness: load_sym(ds_handle, "DisplayServicesSetBrightness"),
            core_display_info: load_sym(cd_handle, "CoreDisplay_DisplayCreateInfoDictionary"),
            cg_display_uuid,
            av_create_with_service: load_sym(iokit_handle, "IOAVServiceCreateWithService"),
            av_write_i2c: load_sym(iokit_handle, "IOAVServiceWriteI2C"),
            av_read_i2c: load_sym(iokit_handle, "IOAVServiceReadI2C"),
            hdr_supports: load_sym(sl_handle, "SLSDisplaySupportsHDRMode")
                .or_else(|| load_sym(cd_handle, "CoreDisplay_Display_SupportsHDRMode")),
            hdr_is_enabled: load_sym(sl_handle, "SLSDisplayIsHDRModeEnabled")
                .or_else(|| load_sym(cd_handle, "CoreDisplay_Display_IsHDRModeEnabled")),
            hdr_set_enabled: load_sym(sl_handle, "SLSDisplaySetHDRModeEnabled")
                .or_else(|| load_sym(cd_handle, "CoreDisplay_Display_SetHDRModeEnabled")),
            set_rotation: load_sym(sl_handle, "SLSSetDisplayRotation"),
        }
    })
}

// ============================================================================
// CoreFoundation helpers
// ============================================================================

fn cf_str(s: &str) -> CFStringRef {
    let cs = CString::new(s).unwrap_or_else(|_| CString::new("").unwrap());
    unsafe { CFStringCreateWithCString(ptr::null(), cs.as_ptr(), K_CF_STRING_ENCODING_UTF8) }
}

unsafe fn cf_string_to_rust(cf: CFStringRef) -> Option<String> {
    if cf.is_null() {
        return None;
    }
    unsafe {
        if CFGetTypeID(cf) != CFStringGetTypeID() {
            return None;
        }
        let len = CFStringGetLength(cf);
        let buf_len = (len as usize).saturating_mul(4).max(64) + 1;
        let mut buf = vec![0u8; buf_len];
        if CFStringGetCString(
            cf,
            buf.as_mut_ptr() as *mut c_char,
            buf_len as isize,
            K_CF_STRING_ENCODING_UTF8,
        ) {
            let cstr = CStr::from_ptr(buf.as_ptr() as *const c_char);
            return Some(cstr.to_string_lossy().into_owned());
        }
        None
    }
}

unsafe fn cf_number_i32(cf: CFTypeRef) -> Option<i32> {
    if cf.is_null() {
        return None;
    }
    unsafe {
        if CFGetTypeID(cf) != CFNumberGetTypeID() {
            return None;
        }
        let mut val: i32 = 0;
        if CFNumberGetValue(cf, K_CF_NUMBER_SINT32_TYPE, &mut val as *mut i32 as *mut c_void) {
            Some(val)
        } else {
            None
        }
    }
}

// ============================================================================
// Power source (Battery vs AC)
// ============================================================================

pub fn is_on_battery() -> bool {
    unsafe {
        let info = IOPSCopyPowerSourcesInfo();
        if info.is_null() {
            return false;
        }
        let src = IOPSGetProvidingPowerSourceType(info);
        let on_battery = cf_string_to_rust(src)
            .map(|s| s == "Battery Power")
            .unwrap_or(false);
        CFRelease(info);
        on_battery
    }
}

// ============================================================================
// Display enumeration, UUID, Name, Modes
// ============================================================================

pub fn display_uuid(display_id: CGDirectDisplayID) -> String {
    if let Some(f) = apis().cg_display_uuid {
        unsafe {
            let uuid_ref = f(display_id);
            if !uuid_ref.is_null() {
                let sref = CFUUIDCreateString(ptr::null(), uuid_ref);
                let out = cf_string_to_rust(sref);
                if !sref.is_null() {
                    CFRelease(sref);
                }
                CFRelease(uuid_ref);
                if let Some(s) = out {
                    if !s.is_empty() {
                        return s;
                    }
                }
            }
        }
    }
    unsafe {
        format!(
            "DISP-{:04X}-{:04X}-{:08X}",
            CGDisplayVendorNumber(display_id),
            CGDisplayModelNumber(display_id),
            CGDisplaySerialNumber(display_id)
        )
    }
}

pub fn display_name(display_id: CGDirectDisplayID, is_builtin: bool) -> String {
    if let Some(f) = apis().core_display_info {
        unsafe {
            let dict = f(display_id);
            if !dict.is_null() {
                let key = cf_str("DisplayProductName");
                let val = CFDictionaryGetValue(dict, key);
                CFRelease(key);
                let mut found: Option<String> = None;
                if !val.is_null() {
                    if CFGetTypeID(val) == CFStringGetTypeID() {
                        found = cf_string_to_rust(val);
                    } else if CFGetTypeID(val) == CFDictionaryGetTypeID() {
                        let en_key = cf_str("en_US");
                        let en_val = CFDictionaryGetValue(val, en_key);
                        CFRelease(en_key);
                        found = cf_string_to_rust(en_val);
                        if found.is_none() {
                            let count = CFDictionaryGetCount(val);
                            if count > 0 {
                                let mut keys = vec![ptr::null(); count as usize];
                                let mut vals = vec![ptr::null(); count as usize];
                                CFDictionaryGetKeysAndValues(
                                    val,
                                    keys.as_mut_ptr(),
                                    vals.as_mut_ptr(),
                                );
                                for v in vals {
                                    if let Some(s) = cf_string_to_rust(v) {
                                        if !s.is_empty() {
                                            found = Some(s);
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                CFRelease(dict);
                if let Some(name) = found {
                    if !name.trim().is_empty() {
                        return name;
                    }
                }
            }
        }
    }
    if is_builtin {
        "Color LCD".to_string()
    } else {
        format!("Display {display_id}")
    }
}

unsafe fn extract_mode(mode: CGDisplayModeRef, current_id: i32) -> DisplayModeInfo {
    unsafe {
        let w = CGDisplayModeGetWidth(mode) as u32;
        let h = CGDisplayModeGetHeight(mode) as u32;
        let pw = CGDisplayModeGetPixelWidth(mode) as u32;
        let ph = CGDisplayModeGetPixelHeight(mode) as u32;
        let hz = CGDisplayModeGetRefreshRate(mode).round().max(0.0) as u32;
        let mid = CGDisplayModeGetIODisplayModeID(mode);
        DisplayModeInfo {
            mode_id: mid,
            width: w,
            height: h,
            refresh_rate: hz,
            hidpi: pw > w || ph > h,
            is_current: mid == current_id,
        }
    }
}

pub fn enumerate_display_modes(display_id: CGDirectDisplayID) -> (DisplayModeInfo, Vec<DisplayModeInfo>) {
    unsafe {
        let cur_ref = CGDisplayCopyDisplayMode(display_id);
        let current_id = if !cur_ref.is_null() {
            CGDisplayModeGetIODisplayModeID(cur_ref)
        } else {
            -1
        };
        let current_info = if !cur_ref.is_null() {
            let info = extract_mode(cur_ref, current_id);
            CGDisplayModeRelease(cur_ref);
            info
        } else {
            DisplayModeInfo {
                mode_id: 0,
                width: CGDisplayPixelsWide(display_id) as u32,
                height: CGDisplayPixelsHigh(display_id) as u32,
                refresh_rate: 60,
                hidpi: false,
                is_current: true,
            }
        };

        let keys = [kCGDisplayShowDuplicateLowResolutionModes];
        let vals = [kCFBooleanTrue];
        let opts = CFDictionaryCreate(
            ptr::null(),
            keys.as_ptr(),
            vals.as_ptr(),
            1,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks,
        );

        let arr = CGDisplayCopyAllDisplayModes(display_id, opts);
        if !opts.is_null() {
            CFRelease(opts);
        }

        let mut dedup: HashMap<(u32, u32, u32, bool), DisplayModeInfo> = HashMap::new();
        if !arr.is_null() {
            let count = CFArrayGetCount(arr);
            for i in 0..count {
                let m = CFArrayGetValueAtIndex(arr, i);
                if m.is_null() || !CGDisplayModeIsUsableForDesktopGUI(m) {
                    continue;
                }
                let info = extract_mode(m, current_id);
                if info.width < 800 || info.height < 600 {
                    continue;
                }
                let k = (info.width, info.height, info.refresh_rate, info.hidpi);
                match dedup.get(&k) {
                    Some(existing) if existing.is_current => {}
                    _ => {
                        dedup.insert(k, info);
                    }
                }
            }
            CFRelease(arr);
        }

        // Always guarantee the active display mode is present and flagged as current
        dedup.insert(
            (
                current_info.width,
                current_info.height,
                current_info.refresh_rate,
                current_info.hidpi,
            ),
            current_info.clone(),
        );

        let mut modes: Vec<DisplayModeInfo> = dedup.into_values().collect();
        modes.sort_by(|a, b| {
            b.width
                .cmp(&a.width)
                .then_with(|| b.height.cmp(&a.height))
                .then_with(|| b.refresh_rate.cmp(&a.refresh_rate))
                .then_with(|| b.hidpi.cmp(&a.hidpi))
        });
        (current_info, modes)
    }
}

pub fn set_display_mode_by_id(display_id: CGDirectDisplayID, mode_id: i32) -> Result<(), String> {
    unsafe {
        // Short-circuit if the requested mode is already active (avoids screen flash)
        let cur_ref = CGDisplayCopyDisplayMode(display_id);
        if !cur_ref.is_null() {
            let cur_id = CGDisplayModeGetIODisplayModeID(cur_ref);
            CGDisplayModeRelease(cur_ref);
            if cur_id == mode_id {
                return Ok(());
            }
        }

        let keys = [kCGDisplayShowDuplicateLowResolutionModes];
        let vals = [kCFBooleanTrue];
        let opts = CFDictionaryCreate(
            ptr::null(),
            keys.as_ptr(),
            vals.as_ptr(),
            1,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks,
        );

        let arr = CGDisplayCopyAllDisplayModes(display_id, opts);
        if !opts.is_null() {
            CFRelease(opts);
        }
        if arr.is_null() {
            return Err(tr(
                "Не удалось получить список режимов дисплея",
                "Failed to query display modes",
            )
            .to_string());
        }

        let mut target_mode: CGDisplayModeRef = ptr::null();
        let count = CFArrayGetCount(arr);
        for i in 0..count {
            let m = CFArrayGetValueAtIndex(arr, i);
            if !m.is_null() && CGDisplayModeGetIODisplayModeID(m) == mode_id {
                target_mode = m;
                break;
            }
        }

        if target_mode.is_null() {
            CFRelease(arr);
            return Err(if crate::i18n::is_russian() {
                format!("Режим mode_id={mode_id} не найден")
            } else {
                format!("Display mode (id={mode_id}) not found")
            });
        }

        let mut cfg: CGDisplayConfigRef = ptr::null_mut();
        let err = CGBeginDisplayConfiguration(&mut cfg);
        if err != 0 {
            CFRelease(arr);
            return Err(format!("CGBeginDisplayConfiguration error {err}"));
        }
        let err = CGConfigureDisplayWithDisplayMode(cfg, display_id, target_mode, ptr::null());
        if err != 0 {
            CGCancelDisplayConfiguration(cfg);
            CFRelease(arr);
            return Err(format!("CGConfigureDisplayWithDisplayMode error {err}"));
        }
        let err = CGCompleteDisplayConfiguration(cfg, K_CG_CONFIGURE_PERMANENTLY);
        CFRelease(arr);
        if err != 0 {
            return Err(format!("CGCompleteDisplayConfiguration error {err}"));
        }
        Ok(())
    }
}

pub fn set_display_mode_spec(
    display_id: CGDirectDisplayID,
    spec: &DisplayModeSpec,
) -> Result<(), String> {
    let (_, modes) = enumerate_display_modes(display_id);
    if let Some(m) = modes
        .iter()
        .find(|m| spec.matches(m.width, m.height, m.refresh_rate, m.hidpi))
    {
        return set_display_mode_by_id(display_id, m.mode_id);
    }
    // Fallback: match resolution & HiDPI regardless of Hz
    if let Some(m) = modes
        .iter()
        .find(|m| m.width == spec.width && m.height == spec.height && m.hidpi == spec.hidpi)
    {
        return set_display_mode_by_id(display_id, m.mode_id);
    }
    Err(if crate::i18n::is_russian() {
        format!("Режим {} недоступен на этом мониторе", spec.label())
    } else {
        format!("Mode {} is unavailable on this display", spec.label())
    })
}

pub fn enumerate_displays() -> Vec<PhysicalDisplay> {
    let mut ids = [0u32; 16];
    let mut count: u32 = 0;
    let err = unsafe { CGGetOnlineDisplayList(ids.len() as u32, ids.as_mut_ptr(), &mut count) };
    if err != 0 {
        return Vec::new();
    }

    let ddc_proxies = scan_av_proxies();
    let external_count = ids[..count as usize]
        .iter()
        .filter(|&&id| unsafe { CGDisplayIsActive(id) != 0 && CGDisplayIsBuiltin(id) == 0 })
        .count();

    let mut out = Vec::new();
    for &id in &ids[..count as usize] {
        if unsafe { CGDisplayIsActive(id) == 0 } {
            continue;
        }
        let is_builtin = unsafe { CGDisplayIsBuiltin(id) != 0 };
        let is_main = unsafe { CGDisplayIsMain(id) != 0 };
        let vendor = unsafe { CGDisplayVendorNumber(id) };
        let model = unsafe { CGDisplayModelNumber(id) };
        let bounds = unsafe { CGDisplayBounds(id) };
        let uuid = display_uuid(id);
        let name = display_name(id, is_builtin);
        let (current_mode, modes) = enumerate_display_modes(id);
        let ddc_available = !is_builtin
            && match_av_proxy(&ddc_proxies, &name, vendor, model, external_count).is_some();
        let supports_hdr = display_supports_hdr(id);
        let hdr_enabled = supports_hdr && display_is_hdr_enabled(id);
        let rotation = (unsafe { CGDisplayRotation(id) }.round() as i32).rem_euclid(360);

        out.push(PhysicalDisplay {
            display_id: id,
            uuid,
            name,
            is_builtin,
            is_main,
            vendor,
            model,
            bounds,
            current_mode,
            modes,
            ddc_available,
            supports_hdr,
            hdr_enabled,
            rotation,
        });
    }

    release_av_proxies(ddc_proxies);

    // Sort: built-in first or main first, then external by x-coordinate
    out.sort_by(|a, b| {
        b.is_main
            .cmp(&a.is_main)
            .then_with(|| a.bounds.origin.x.total_cmp(&b.bounds.origin.x))
    });
    out
}

// ============================================================================
// Built-in Apple Brightness (DisplayServices)
// ============================================================================

pub fn get_builtin_brightness(display_id: CGDirectDisplayID) -> Option<f32> {
    let f = apis().ds_get_brightness?;
    let mut val: f32 = 0.0;
    let rc = unsafe { f(display_id, &mut val) };
    if rc == 0 {
        Some(val.clamp(0.0, 1.0))
    } else {
        None
    }
}

pub fn set_builtin_brightness(display_id: CGDirectDisplayID, value: f32) -> bool {
    let Some(f) = apis().ds_set_brightness else {
        return false;
    };
    let rc = unsafe { f(display_id, value.clamp(0.0, 1.0)) };
    rc == 0
}

// ============================================================================
// HDR, Display Rotation, and Main Display Switching
// ============================================================================

pub fn display_supports_hdr(display_id: CGDirectDisplayID) -> bool {
    let Some(f) = apis().hdr_supports else {
        return false;
    };
    unsafe { f(display_id) }
}

pub fn display_is_hdr_enabled(display_id: CGDirectDisplayID) -> bool {
    let Some(f) = apis().hdr_is_enabled else {
        return false;
    };
    unsafe { f(display_id) }
}

pub fn set_hdr_enabled(display_id: CGDirectDisplayID, enabled: bool) -> Result<(), String> {
    let f = apis()
        .hdr_set_enabled
        .ok_or_else(|| "HDR API unavailable".to_string())?;
    let rc = unsafe { f(display_id, enabled) };
    if rc == 0 {
        Ok(())
    } else {
        Err(format!("HDR switch failed (rc={rc})"))
    }
}

pub fn set_display_rotation(display_id: CGDirectDisplayID, degrees: i32) -> Result<(), String> {
    let normalized = match degrees.rem_euclid(360) {
        90 => 90,
        180 => 180,
        270 => 270,
        _ => 0,
    };
    let f = apis()
        .set_rotation
        .ok_or_else(|| "Rotation API unavailable".to_string())?;
    let rc = unsafe { f(display_id, normalized) };
    if rc == 0 {
        Ok(())
    } else {
        Err(format!("Rotation failed (rc={rc})"))
    }
}

pub fn make_main_display(display_id: CGDirectDisplayID) -> Result<(), String> {
    let mut ids = [0u32; 16];
    let mut count: u32 = 0;
    let err = unsafe { CGGetOnlineDisplayList(ids.len() as u32, ids.as_mut_ptr(), &mut count) };
    if err != 0 {
        return Err(format!("CGGetOnlineDisplayList error {err}"));
    }
    let target_bounds = unsafe { CGDisplayBounds(display_id) };
    let dx = target_bounds.origin.x.round() as i32;
    let dy = target_bounds.origin.y.round() as i32;
    if dx == 0 && dy == 0 {
        return Ok(());
    }

    unsafe {
        let mut cfg: CGDisplayConfigRef = ptr::null_mut();
        let e1 = CGBeginDisplayConfiguration(&mut cfg);
        if e1 != 0 {
            return Err(format!("CGBeginDisplayConfiguration error {e1}"));
        }
        for &id in &ids[..count as usize] {
            if CGDisplayIsActive(id) == 0 {
                continue;
            }
            let b = CGDisplayBounds(id);
            let nx = b.origin.x.round() as i32 - dx;
            let ny = b.origin.y.round() as i32 - dy;
            let ec = CGConfigureDisplayOrigin(cfg, id, nx, ny);
            if ec != 0 {
                CGCancelDisplayConfiguration(cfg);
                return Err(format!("CGConfigureDisplayOrigin error {ec}"));
            }
        }
        let e2 = CGCompleteDisplayConfiguration(cfg, K_CG_CONFIGURE_PERMANENTLY);
        if e2 != 0 {
            return Err(format!("CGCompleteDisplayConfiguration error {e2}"));
        }
    }
    Ok(())
}

// ============================================================================
// Software Color Correction (Gamma / Contrast / Gain / Temperature / Sub-zero LUT)
// ============================================================================

pub fn apply_color_lut(
    display_id: CGDirectDisplayID,
    contrast: f32,
    gain: f32,
    gamma: f32,
    temperature: f32,
    brightness: f32,
) -> Result<(), String> {
    let neutral = contrast.abs() < 0.001
        && gain.abs() < 0.001
        && gamma.abs() < 0.001
        && temperature.abs() < 0.001
        && (brightness - 1.0).abs() < 0.001;

    if neutral {
        let err = unsafe {
            CGSetDisplayTransferByFormula(
                display_id, 0.0, 1.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0, 1.0,
            )
        };
        if err != 0 {
            return Err(format!("CGSetDisplayTransferByFormula error {err}"));
        }
        return Ok(());
    }

    let mut r_table = [0.0f32; 256];
    let mut g_table = [0.0f32; 256];
    let mut b_table = [0.0f32; 256];
    let gamma_exp = 2.0_f32.powf(-gamma.clamp(-0.5, 0.5));
    let contrast_mult = (1.0 + contrast.clamp(-0.5, 0.5) * 1.5).max(0.1);
    let gain_mult = (1.0 + gain.clamp(-0.5, 0.5)).max(0.1);
    let bright_mult = brightness.clamp(0.0, 1.0);

    // Warmth (> 0): softer blue & slightly softer green; Cool (< 0): softer red & green
    let temp = temperature.clamp(-0.5, 0.5);
    let (r_t, g_t, b_t) = if temp >= 0.0 {
        (1.0, 1.0 - temp * 0.28, 1.0 - temp * 0.68)
    } else {
        let c = -temp;
        (1.0 - c * 0.36, 1.0 - c * 0.12, 1.0)
    };

    for i in 0..256 {
        let t = i as f32 / 255.0;
        let mut v = t.powf(gamma_exp);
        v = ((v - 0.5) * contrast_mult + 0.5).clamp(0.0, 1.0);
        v = (v * gain_mult).clamp(0.0, 1.0);
        v = (v * bright_mult).clamp(0.0, 1.0);
        r_table[i] = (v * r_t).clamp(0.0, 1.0);
        g_table[i] = (v * g_t).clamp(0.0, 1.0);
        b_table[i] = (v * b_t).clamp(0.0, 1.0);
    }

    let err = unsafe {
        CGSetDisplayTransferByTable(
            display_id,
            256,
            r_table.as_ptr(),
            g_table.as_ptr(),
            b_table.as_ptr(),
        )
    };
    if err != 0 {
        return Err(format!("CGSetDisplayTransferByTable error {err}"));
    }
    Ok(())
}

// ============================================================================
// Apple Silicon DDC/CI over IOAVService
// ============================================================================

#[derive(Clone, Debug)]
struct AvProxyInfo {
    service_entry: u32,
    product_name: Option<String>,
    vendor: Option<u32>,
    model: Option<u32>,
}

fn scan_av_proxies() -> Vec<AvProxyInfo> {
    let mut results = Vec::new();
    let cname = CString::new("DCPAVServiceProxy").unwrap();
    let mut iter: u32 = 0;
    let kr = unsafe {
        let matching = IOServiceMatching(cname.as_ptr());
        if matching.is_null() {
            return results;
        }
        IOServiceGetMatchingServices(0, matching, &mut iter)
    };
    if kr != 0 || iter == 0 {
        return results;
    }

    let plane = CString::new("IOService").unwrap();
    let key_location = cf_str("Location");
    let key_prod_attrs = cf_str("ProductAttributes");
    let key_edid = cf_str("EDID");
    let key_prod_name = cf_str("ProductName");
    let key_legacy_vendor = cf_str("LegacyManufacturerID");
    let key_prod_id = cf_str("ProductID");

    loop {
        let entry = unsafe { IOIteratorNext(iter) };
        if entry == 0 {
            break;
        }

        // Skip embedded built-in panel
        let loc_ref = unsafe { IORegistryEntryCreateCFProperty(entry, key_location, ptr::null(), 0) };
        let is_embedded = if !loc_ref.is_null() {
            let s = unsafe { cf_string_to_rust(loc_ref) };
            unsafe { CFRelease(loc_ref) };
            s.as_deref() == Some("Embedded")
        } else {
            false
        };

        if is_embedded {
            unsafe { IOObjectRelease(entry) };
            continue;
        }

        let mut product_name = None;
        let mut vendor = None;
        let mut model = None;

        // Try ProductAttributes in parent/ancestor IOService chain
        let attrs_ref = unsafe {
            IORegistryEntrySearchCFProperty(
                entry,
                plane.as_ptr(),
                key_prod_attrs,
                ptr::null(),
                K_IO_REGISTRY_ITERATE_RECURSIVELY | K_IO_REGISTRY_ITERATE_PARENTS,
            )
        };
        if !attrs_ref.is_null() {
            unsafe {
                if CFGetTypeID(attrs_ref) == CFDictionaryGetTypeID() {
                    let pn = CFDictionaryGetValue(attrs_ref, key_prod_name);
                    product_name = cf_string_to_rust(pn);
                    let lv = CFDictionaryGetValue(attrs_ref, key_legacy_vendor);
                    vendor = cf_number_i32(lv).map(|v| v as u32);
                    let pi = CFDictionaryGetValue(attrs_ref, key_prod_id);
                    model = cf_number_i32(pi).map(|v| v as u32);
                }
                CFRelease(attrs_ref);
            }
        }

        // Fallback: parse EDID manufacturer + product code (bytes 8..12)
        if vendor.is_none() || model.is_none() {
            let edid_ref = unsafe {
                IORegistryEntrySearchCFProperty(
                    entry,
                    plane.as_ptr(),
                    key_edid,
                    ptr::null(),
                    K_IO_REGISTRY_ITERATE_RECURSIVELY | K_IO_REGISTRY_ITERATE_PARENTS,
                )
            };
            if !edid_ref.is_null() {
                unsafe {
                    if CFGetTypeID(edid_ref) == CFDataGetTypeID() && CFDataGetLength(edid_ref) >= 12
                    {
                        let ptr = CFDataGetBytePtr(edid_ref);
                        let bytes = std::slice::from_raw_parts(ptr, 12);
                        let edid_vendor = ((bytes[8] as u32) << 8) | (bytes[9] as u32);
                        let edid_model = ((bytes[11] as u32) << 8) | (bytes[10] as u32);
                        if vendor.is_none() {
                            vendor = Some(edid_vendor);
                        }
                        if model.is_none() {
                            model = Some(edid_model);
                        }
                    }
                    CFRelease(edid_ref);
                }
            }
        }

        // Release entry here when just scanning; open fresh when doing DDC
        results.push(AvProxyInfo {
            service_entry: entry,
            product_name,
            vendor,
            model,
        });
    }

    unsafe {
        CFRelease(key_location);
        CFRelease(key_prod_attrs);
        CFRelease(key_edid);
        CFRelease(key_prod_name);
        CFRelease(key_legacy_vendor);
        CFRelease(key_prod_id);
        IOObjectRelease(iter);
    }

    results
}

fn release_av_proxies(proxies: Vec<AvProxyInfo>) {
    for p in proxies {
        unsafe {
            IOObjectRelease(p.service_entry);
        }
    }
}

fn match_av_proxy<'a>(
    proxies: &'a [AvProxyInfo],
    display_name: &str,
    vendor: u32,
    model: u32,
    external_display_count: usize,
) -> Option<&'a AvProxyInfo> {
    if proxies.is_empty() {
        return None;
    }
    // 1. Exact vendor + model match
    if let Some(p) = proxies
        .iter()
        .find(|p| p.vendor == Some(vendor) && p.model == Some(model))
    {
        return Some(p);
    }
    // 2. Exact product name match
    if !display_name.is_empty() {
        if let Some(p) = proxies
            .iter()
            .find(|p| p.product_name.as_deref() == Some(display_name))
        {
            return Some(p);
        }
    }
    // 3. Single external display & single external proxy fallback
    if external_display_count == 1 && proxies.len() == 1 {
        return proxies.first();
    }
    None
}

fn open_av_service_for_display(
    display_name: &str,
    vendor: u32,
    model: u32,
    external_display_count: usize,
) -> Option<CFTypeRef> {
    let create_fn = apis().av_create_with_service?;
    let proxies = scan_av_proxies();
    let matched_entry = match_av_proxy(&proxies, display_name, vendor, model, external_display_count)
        .map(|p| p.service_entry);

    let av_service = matched_entry.and_then(|entry| {
        let svc = unsafe { create_fn(ptr::null(), entry) };
        if svc.is_null() { None } else { Some(svc) }
    });
    release_av_proxies(proxies);
    av_service
}

pub fn ddc_write_vcp(
    display_name: &str,
    vendor: u32,
    model: u32,
    external_display_count: usize,
    vcp: u8,
    value: u16,
) -> Result<(), String> {
    let write_fn = apis()
        .av_write_i2c
        .ok_or_else(|| "IOAVServiceWriteI2C недоступен".to_string())?;
    let svc = open_av_service_for_display(display_name, vendor, model, external_display_count)
        .ok_or_else(|| format!("DDC сервис не найден для {display_name}"))?;

    let hi = ((value >> 8) & 0xFF) as u8;
    let lo = (value & 0xFF) as u8;
    let mut packet = [0x84u8, 0x03, vcp, hi, lo, 0x00];
    let mut chk = 0x6Eu8 ^ 0x51;
    for &b in &packet[..5] {
        chk ^= b;
    }
    packet[5] = chk;

    let mut last_err = 0i32;
    for attempt in 0..2 {
        last_err = unsafe {
            write_fn(
                svc,
                0x37,
                0x51,
                packet.as_mut_ptr() as *mut c_void,
                packet.len() as u32,
            )
        };
        if attempt == 0 {
            thread::sleep(Duration::from_millis(10));
        }
    }
    unsafe { CFRelease(svc) };

    if last_err == 0 {
        Ok(())
    } else {
        Err(format!("DDC write VCP 0x{vcp:02X} failed (kr=0x{last_err:X})"))
    }
}

pub fn ddc_read_vcp(
    display_name: &str,
    vendor: u32,
    model: u32,
    external_display_count: usize,
    vcp: u8,
) -> Result<DdcValue, String> {
    let write_fn = apis()
        .av_write_i2c
        .ok_or_else(|| "IOAVServiceWriteI2C недоступен".to_string())?;
    let read_fn = apis()
        .av_read_i2c
        .ok_or_else(|| "IOAVServiceReadI2C недоступен".to_string())?;
    let svc = open_av_service_for_display(display_name, vendor, model, external_display_count)
        .ok_or_else(|| format!("DDC сервис не найден для {display_name}"))?;

    let mut req = [0x82u8, 0x01, vcp, 0x6Eu8 ^ 0x51 ^ 0x82 ^ 0x01 ^ vcp];
    let mut reply = [0u8; 11];

    for _attempt in 0..3 {
        let w = unsafe {
            write_fn(
                svc,
                0x37,
                0x51,
                req.as_mut_ptr() as *mut c_void,
                req.len() as u32,
            )
        };
        if w != 0 {
            thread::sleep(Duration::from_millis(20));
            continue;
        }
        thread::sleep(Duration::from_millis(40));
        reply.fill(0);
        let r = unsafe {
            read_fn(
                svc,
                0x37,
                0x00,
                reply.as_mut_ptr() as *mut c_void,
                reply.len() as u32,
            )
        };
        if r == 0 && reply[0] == 0x6E && reply[2] == 0x02 && reply[3] == 0x00 && reply[4] == vcp {
            let mut chk = 0x50u8;
            for &b in &reply[..10] {
                chk ^= b;
            }
            if chk == reply[10] {
                let max = ((reply[6] as u16) << 8) | (reply[7] as u16);
                let cur = ((reply[8] as u16) << 8) | (reply[9] as u16);
                unsafe { CFRelease(svc) };
                return Ok(DdcValue { current: cur, max });
            }
        }
        thread::sleep(Duration::from_millis(25));
    }

    unsafe { CFRelease(svc) };
    Err(format!("DDC read VCP 0x{vcp:02X} timeout/checksum error"))
}
