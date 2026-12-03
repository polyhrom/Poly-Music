//! Public plugin contract — see PROMPT.md §10. Sandboxing moves from a JS isolate to a
//! WASM runtime (wasmtime, wired up in Stage 8): a plugin is a compiled `.wasm` module,
//! so third parties can write plugins in Rust, AssemblyScript, C, or anything else that
//! targets `wasm32-unknown-unknown` / WASI. Every extension point below is the same
//! trait a built-in module implements — no privileged internal-only API.

use serde::{Deserialize, Serialize};

pub const PLUGIN_API_VERSION: &str = "0.1.0";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub enum PluginPermission {
    Network,
    NetworkDomain(String),
    LibraryRead,
    LibraryWrite,
    FilesRead,
    Downloads,
    Ui,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginManifest {
    pub id: String,
    pub name: String,
    pub version: String,
    pub author: String,
    pub description: String,
    pub icon: Option<String>,
    pub api_version: String,
    pub permissions: Vec<PluginPermission>,
    /// Relative path to the compiled `.wasm` entry point inside the plugin bundle.
    pub entry: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
pub enum ExtensionPointKind {
    SourceProvider,
    MetadataProvider,
    AudioEffect,
    Recommender,
    AutoTagger,
    UiContribution,
    Importer,
    Exporter,
    Scrobbler,
}

/// Event hooks a plugin can subscribe to; dispatched by the host after the
/// corresponding built-in action completes. Implemented on the host side as calls
/// into the plugin's exported WASM functions when present.
pub trait PluginEventHooks {
    fn on_track_start(&mut self, _track_id: &str) {}
    fn on_track_end(&mut self, _track_id: &str) {}
    fn on_skip(&mut self, _track_id: &str, _position_sec: f64) {}
    fn on_like(&mut self, _track_id: &str) {}
    fn on_download_complete(&mut self, _track_id: &str) {}
    fn on_library_scan(&mut self) {}
    fn on_queue_change(&mut self, _track_ids: &[String]) {}
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PluginCommand {
    pub id: String,
    pub title: String,
}
