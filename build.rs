use std::env;
use std::fs;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=src/macos_ui.m");
    println!("cargo:rerun-if-changed=src/macos_ui.h");
    println!("cargo:rerun-if-changed=BUILD");

    let version = env::var("CARGO_PKG_VERSION").unwrap_or_else(|_| "0.1.0".to_string());
    let build_num = fs::read_to_string("BUILD")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "1".to_string());
    println!("cargo:rustc-env=LUMABAR_BUILD={build_num}");

    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR not set"));
    let obj_path = out_dir.join("macos_ui.o");
    let lib_path = out_dir.join("liblumabar_ui.a");

    let opt_flag = if env::var("PROFILE").as_deref() == Ok("release") {
        "-Os"
    } else {
        "-O0"
    };

    let def_ver = format!("-DLUMABAR_VERSION=\"{version}\"");
    let def_build = format!("-DLUMABAR_BUILD=\"{build_num}\"");

    let status = Command::new("clang")
        .args([
            "-fobjc-arc",
            "-fmodules",
            opt_flag,
            "-Wall",
            "-Wextra",
            "-Wno-unused-parameter",
            "-Wno-deprecated-declarations",
            &def_ver,
            &def_build,
            "-Isrc",
            "-c",
            "src/macos_ui.m",
            "-o",
        ])
        .arg(&obj_path)
        .status()
        .expect("Failed to invoke clang to compile src/macos_ui.m");

    if !status.success() {
        panic!("clang failed to compile src/macos_ui.m");
    }

    let ar_status = Command::new("ar")
        .args(["rcs"])
        .arg(&lib_path)
        .arg(&obj_path)
        .status()
        .expect("Failed to invoke ar");

    if !ar_status.success() {
        panic!("ar failed to create liblumabar_ui.a");
    }

    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=lumabar_ui");
    println!("cargo:rustc-link-lib=framework=AppKit");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=CoreGraphics");
    println!("cargo:rustc-link-lib=framework=CoreFoundation");
    println!("cargo:rustc-link-lib=framework=QuartzCore");
    println!("cargo:rustc-link-lib=framework=AVFoundation");
    println!("cargo:rustc-link-lib=framework=CoreMedia");
    println!("cargo:rustc-link-lib=framework=CoreVideo");
    println!("cargo:rustc-link-lib=framework=IOKit");
    println!("cargo:rustc-link-lib=framework=ColorSync");
    println!("cargo:rustc-link-lib=framework=ServiceManagement");
    println!("cargo:rustc-link-lib=framework=ScreenCaptureKit");
}
