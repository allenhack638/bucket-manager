/// Tauri's default Windows app manifest: Common Controls v6, which the
/// dialogs need.
const APP_MANIFEST: &str = r#"<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <dependency>
    <dependentAssembly>
      <assemblyIdentity
        type="win32"
        name="Microsoft.Windows.Common-Controls"
        version="6.0.0.0"
        processorArchitecture="*"
        publicKeyToken="6595b64144ccf1df"
        language="*"
      />
    </dependentAssembly>
  </dependency>
</assembly>
"#;

fn main() {
    let mut attributes = tauri_build::Attributes::new();
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
        // tauri-build embeds the manifest in the app binary only, so test
        // executables that build a (mock) app fail to start with
        // STATUS_ENTRYPOINT_NOT_FOUND. Have the linker embed the same
        // manifest in every executable instead, as Tauri does for its own
        // tests. /MANIFESTUAC:NO keeps the linker from adding anything else.
        let manifest = std::path::PathBuf::from(std::env::var("OUT_DIR").unwrap()).join("app.manifest");
        std::fs::write(&manifest, APP_MANIFEST).expect("write app manifest");
        println!("cargo:rustc-link-arg=/MANIFEST:EMBED");
        println!("cargo:rustc-link-arg=/MANIFESTINPUT:{}", manifest.display());
        println!("cargo:rustc-link-arg=/MANIFESTUAC:NO");
        attributes = attributes
            .windows_attributes(tauri_build::WindowsAttributes::new_without_app_manifest());
    }
    if let Err(error) = tauri_build::try_build(attributes) {
        println!("{error:#}");
        std::process::exit(1);
    }
}
