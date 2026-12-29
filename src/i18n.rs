//! Automatic OS language detection (Russian or English) from macOS preferred languages.

use std::ffi::{CStr, c_char, c_void};
use std::sync::OnceLock;

type CFArrayRef = *const c_void;
type CFStringRef = *const c_void;
type CFTypeRef = *const c_void;

const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;

unsafe extern "C" {
    fn CFLocaleCopyPreferredLanguages() -> CFArrayRef;
    fn CFArrayGetCount(the_array: CFArrayRef) -> isize;
    fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: isize) -> *const c_void;
    fn CFStringGetCString(
        the_string: CFStringRef,
        buffer: *mut c_char,
        buffer_size: isize,
        encoding: u32,
    ) -> bool;
    fn CFRelease(cf: CFTypeRef);
}

static IS_RUSSIAN: OnceLock<bool> = OnceLock::new();

pub fn is_russian() -> bool {
    *IS_RUSSIAN.get_or_init(|| {
        unsafe {
            let langs = CFLocaleCopyPreferredLanguages();
            if !langs.is_null() {
                let count = CFArrayGetCount(langs);
                let mut result = None;
                if count > 0 {
                    let first = CFArrayGetValueAtIndex(langs, 0);
                    if !first.is_null() {
                        let mut buf = [0u8; 64];
                        if CFStringGetCString(
                            first,
                            buf.as_mut_ptr() as *mut c_char,
                            buf.len() as isize,
                            K_CF_STRING_ENCODING_UTF8,
                        ) {
                            let s = CStr::from_ptr(buf.as_ptr() as *const c_char)
                                .to_string_lossy()
                                .to_ascii_lowercase();
                            result = Some(s.starts_with("ru"));
                        }
                    }
                }
                CFRelease(langs);
                if let Some(ru) = result {
                    return ru;
                }
            }
        }
        std::env::var("LANG")
            .map(|v| v.to_ascii_lowercase().starts_with("ru"))
            .unwrap_or(false)
    })
}

#[inline]
pub fn tr<'a>(ru: &'a str, en: &'a str) -> &'a str {
    if is_russian() { ru } else { en }
}
