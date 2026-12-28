//! On macOS, embeds `macos/Info.plist` in the `ironpet` binary (and in the dev-only calendar check, when it is built), so macOS finds the
//! usage texts for Calendar and Reminders in a plain binary that is not in an app bundle. A signed bundle (#1262) carries its own copy.
//! Nothing changes on Windows and Linux.

fn main() {
    println!("cargo:rerun-if-changed=macos/Info.plist");
    println!("cargo:rerun-if-changed=build.rs");
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        let manifest = std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets the manifest folder");
        let plist = format!("{manifest}/macos/Info.plist");
        for bin in ["ironpet", "ironpet-calendar-check"] {
            println!("cargo:rustc-link-arg-bin={bin}=-Wl,-sectcreate,__TEXT,__info_plist,{plist}");
        }
    }
}
