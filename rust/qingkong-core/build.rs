use std::env;
use std::path::{Path, PathBuf};

fn collect_c_files(dir: &Path, out: &mut Vec<PathBuf>) {
    if let Ok(entries) = std::fs::read_dir(dir) {
        let mut paths: Vec<PathBuf> = entries.filter_map(|e| e.ok().map(|x| x.path())).collect();
        paths.sort();
        for p in paths {
            if p.extension().and_then(|e| e.to_str()) == Some("c") {
                out.push(p);
            }
        }
    }
}

fn main() {
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let opus_dir = manifest_dir.join("third_party").join("opus");
    let prefix_header = opus_dir.join("qk_opus_prefix.h");

    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=include/qingkong_core.h");
    println!("cargo:rerun-if-changed=third_party/opus/qk_opus_prefix.h");
    println!("cargo:rerun-if-changed=third_party/opus/qk_opus_shim.c");

    let mut c_files = Vec::new();
    collect_c_files(&opus_dir.join("celt"), &mut c_files);
    collect_c_files(&opus_dir.join("silk"), &mut c_files);
    collect_c_files(&opus_dir.join("silk").join("float"), &mut c_files);
    collect_c_files(&opus_dir.join("src"), &mut c_files);
    c_files.push(opus_dir.join("qk_opus_shim.c"));

    let target_env = env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();

    let mut build = cc::Build::new();
    build
        .warnings(false)
        .opt_level(3)
        .define("OPUS_BUILD", None)
        .define("USE_ALLOCA", None)
        .define("PACKAGE_VERSION", Some("\"1.5.2\""))
        .include(opus_dir.join("include"))
        .include(opus_dir.join("celt"))
        .include(opus_dir.join("silk"))
        .include(opus_dir.join("silk").join("float"))
        .include(opus_dir.join("src"));

    if target_env == "msvc" {
        build.flag(&format!("/FI{}", prefix_header.display()));
    } else {
        build
            .define("HAVE_LRINTF", None)
            .define("HAVE_LRINT", None)
            .flag("-include")
            .flag(prefix_header.to_str().expect("valid UTF-8 path"));
        if target_os == "macos" && env::var("MACOSX_DEPLOYMENT_TARGET").is_err() {
            build.flag("-mmacosx-version-min=15.0");
        }
    }

    for f in &c_files {
        build.file(f);
    }

    build.compile("qk_opus");

    // Link math library on Unix/Android where libm is separate
    if target_os == "linux" || target_os == "android" {
        println!("cargo:rustc-link-lib=m");
    }
}
