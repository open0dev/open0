// SPDX-License-Identifier: Apache-2.0
//! Control messages (JSON payloads), field for field as `Messages.swift` encodes them.
//! Swift leaves out `nil` optionals, so `None` is skipped here too.

use crate::b64;
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConnectionMode {
    Tailscale,
    #[default]
    Tailcat,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SessionKind {
    Screen,
    Terminal,
    /// The Mac's questions for its person (docs/PROTOCOL.md). These hosts ask none, so they refuse it.
    Approve,
    /// A kind from a newer client: refused, not a broken hello.
    #[serde(other)]
    Unknown,
}

/// `{cols, rows}` of a terminal.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalSize {
    pub cols: i64,
    pub rows: i64,
}

impl TerminalSize {
    /// The same size, forced into a range every shell can handle (as `TerminalSize.clamped`).
    pub fn clamped(self) -> TerminalSize {
        TerminalSize { cols: self.cols.clamp(10, 500), rows: self.rows.clamp(4, 300) }
    }
}

impl Default for TerminalSize {
    fn default() -> Self {
        TerminalSize { cols: 80, rows: 24 }
    }
}

/// `terminalExit`: the shell ended with this code.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalExit {
    pub code: i32,
}

/// `{kind, model?, os?}`. `kind` is text: receivers keep only kinds they know.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeviceInfo {
    pub kind: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub os: Option<String>,
}

impl DeviceInfo {
    /// Plain short text only, as `DeviceInfo.checked` keeps it. It comes from the other end.
    pub fn checked(&self) -> DeviceInfo {
        fn clean(s: &str) -> Option<String> {
            let kept: String =
                s.chars().take(200).filter(|c| c.is_ascii_alphanumeric() || " -.,()".contains(*c)).take(40).collect();
            let t = kept.trim();
            (!t.is_empty()).then(|| t.to_string())
        }
        const KINDS: [&str; 10] =
            ["macbook", "macmini", "macstudio", "macpro", "imac", "mac", "iphone", "ipad", "linux", "pc"];
        DeviceInfo {
            kind: if KINDS.contains(&self.kind.as_str()) { self.kind.clone() } else { String::new() },
            model: self.model.as_deref().and_then(clean),
            os: self.os.as_deref().and_then(clean),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hello {
    pub protocol_version: i64,
    #[serde(rename = "deviceID", default, skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    pub device_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub probe: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<SessionKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub terminal_size: Option<TerminalSize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub find_macs: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<DeviceInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "b64::opt_data")]
    pub host_nonce: Option<Vec<u8>>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Challenge {
    pub protocol_version: i64,
    pub host_name: String,
    #[serde(with = "b64::data")]
    pub nonce: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Auth {
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(with = "b64::data")]
    pub mac: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayInfo {
    pub id: u32,
    pub name: String,
    pub pixel_width: i64,
    pub pixel_height: i64,
}

/// What the host can do. This host sets only what it supports; every other
/// `accepts*` stays out, so clients hide those features.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthOk {
    #[serde(rename = "hostID")]
    pub host_id: String,
    pub host_name: String,
    pub via: ConnectionMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_description: Option<String>,
    pub displays: Vec<DisplayInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub auto_revoke_days: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<SessionKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepts_quality: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hosts_terminal: Option<bool>,
    /// False on a host with no screen to share (a server): newer clients hide Screen. Left out otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hosts_screen: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<DeviceInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "b64::opt_data")]
    pub host_key: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none", with = "b64::opt_data")]
    pub host_proof: Option<Vec<u8>>,
    /// The host sends `lockState` and takes `unlockKey` and `unlock` (screen sessions only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepts_unlock: Option<bool>,
    /// The host can leave its pointer out of the picture (`PointerRequest`; screen sessions only).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub accepts_pointer: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairRequest {
    pub protocol_version: i64,
    #[serde(with = "b64::data")]
    pub token: Vec<u8>,
    pub device_name: String,
    /// "nodekey:…". Goes on the Tailcat allowlist.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailcat_public_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<DeviceInfo>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HostRoutes {
    /// Secret: treat like a password.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailcat_address: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tailscale_endpoint: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairResponse {
    #[serde(rename = "hostID")]
    pub host_id: String,
    pub host_name: String,
    #[serde(rename = "deviceID")]
    pub device_id: String,
    #[serde(with = "b64::data")]
    pub device_secret: Vec<u8>,
    pub routes: HostRoutes,
    pub port: u16,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hosts_terminal: Option<bool>,
    /// False on a host with no screen to share (a server): newer clients hide Screen. Left out otherwise.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hosts_screen: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<DeviceInfo>,
    /// Get Help: the client forgets this host when the session ends. Older clients ignore it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub one_time: Option<bool>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Refused {
    pub reason: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub no_terminal: Option<bool>,
    /// `removed`, `needsApproval`, `notAllowed` or `notAsked` (docs/PROTOCOL.md).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
}

impl Refused {
    pub fn new(reason: impl Into<String>) -> Self {
        Self { reason: reason.into(), no_terminal: None, code: None }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Ping {
    pub t: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum QualityLevel {
    Low,
    Balanced,
    High,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct QualityRequest {
    pub level: QualityLevel,
}

/// Whether the picture shows the host's pointer. A client on a slow connection draws it itself
/// while it moves. Every session starts with it shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PointerRequest {
    pub shown: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ScrollPhase {
    Began,
    Changed,
    Ended,
    Momentum,
}

/// Input from the client, as Swift's synthesized `Codable` writes the enum:
/// `{"pointerMove":{"x":…,"y":…}}`, `{"button":{"_0":"left","down":true,"clickCount":1}}`,
/// `{"text":{"_0":"…"}}`, `{"releaseAll":{}}`.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum InputEvent {
    /// Absolute, normalized 0…1 to the streamed display.
    PointerMove {
        x: f64,
        y: f64,
    },
    /// Relative, in display points.
    PointerDelta {
        dx: f64,
        dy: f64,
    },
    Button {
        #[serde(rename = "_0")]
        button: MouseButton,
        down: bool,
        click_count: i64,
    },
    /// Points. dy > 0 means the fingers moved down (content above is revealed).
    Scroll {
        dx: f64,
        dy: f64,
        phase: ScrollPhase,
    },
    /// USB HID usage, page 7.
    Key {
        hid_usage: u16,
        down: bool,
    },
    Text {
        #[serde(rename = "_0")]
        text: String,
    },
    ReleaseAll {},
}

#[cfg(test)]
mod tests {
    use super::*;

    // Golden JSON from Swift's JSONEncoder (sorted keys) for the same values.
    const SWIFT_INPUT: [&str; 7] = [
        r#"{"pointerMove":{"x":0.25,"y":0.5}}"#,
        r#"{"pointerDelta":{"dx":-3,"dy":4.5}}"#,
        r#"{"button":{"_0":"left","clickCount":2,"down":true}}"#,
        r#"{"scroll":{"dx":0,"dy":12,"phase":"changed"}}"#,
        r#"{"key":{"down":true,"hidUsage":4}}"#,
        r#"{"text":{"_0":"héllo\/"}}"#,
        r#"{"releaseAll":{}}"#,
    ];

    #[test]
    fn decodes_swift_input_events() {
        let got: Vec<InputEvent> = SWIFT_INPUT.iter().map(|s| serde_json::from_str(s).unwrap()).collect();
        assert_eq!(
            got,
            vec![
                InputEvent::PointerMove { x: 0.25, y: 0.5 },
                InputEvent::PointerDelta { dx: -3.0, dy: 4.5 },
                InputEvent::Button { button: MouseButton::Left, down: true, click_count: 2 },
                InputEvent::Scroll { dx: 0.0, dy: 12.0, phase: ScrollPhase::Changed },
                InputEvent::Key { hid_usage: 4, down: true },
                InputEvent::Text { text: "héllo/".into() },
                InputEvent::ReleaseAll {},
            ]
        );
    }

    #[test]
    fn input_events_round_trip() {
        for s in SWIFT_INPUT {
            let e: InputEvent = serde_json::from_str(s).unwrap();
            let again: InputEvent = serde_json::from_slice(&serde_json::to_vec(&e).unwrap()).unwrap();
            assert_eq!(e, again);
        }
        assert_eq!(serde_json::to_string(&InputEvent::ReleaseAll {}).unwrap(), r#"{"releaseAll":{}}"#);
    }

    #[test]
    fn data_is_padded_base64_and_ids_keep_their_case() {
        // Swift: {"nonce":"AQID+vv8\/Q=="} for Data([1,2,3,250,251,252,253])
        let c: Challenge =
            serde_json::from_str(r#"{"protocolVersion":1,"hostName":"PC","nonce":"AQID+vv8\/Q=="}"#).unwrap();
        assert_eq!(c.nonce, vec![1, 2, 3, 250, 251, 252, 253]);
        assert!(serde_json::to_string(&c).unwrap().contains(r#""nonce":"AQID+vv8/Q==""#));

        let ok = AuthOk {
            host_id: "H".into(),
            host_name: "PC".into(),
            via: ConnectionMode::Tailcat,
            hosts_terminal: Some(false),
            host_key: Some(vec![0; 2]),
            ..Default::default()
        };
        let v: serde_json::Value = serde_json::to_value(&ok).unwrap();
        assert_eq!(v["hostID"], "H");
        assert_eq!(v["via"], "tailcat");
        assert_eq!(v["hostsTerminal"], false);
        assert_eq!(v["hostKey"], "AAA=");
        assert!(v.get("acceptsQuality").is_none() && v.get("hostProof").is_none());
    }

    #[test]
    fn hello_with_a_kind_this_host_lacks() {
        for (kind, expected) in [("approve", SessionKind::Approve), ("call", SessionKind::Unknown)] {
            let json = format!(r#"{{"protocolVersion":1,"deviceName":"Ann's iPhone","kind":"{kind}","canWait":true}}"#);
            let h: Hello = serde_json::from_str(&json).unwrap();
            assert_eq!(h.kind, Some(expected));
        }
    }

    #[test]
    fn hello_from_a_client() {
        let h: Hello = serde_json::from_str(
            r#"{"protocolVersion":1,"deviceID":"D","deviceName":"Ann's iPhone","kind":"screen",
                "device":{"kind":"iphone","model":"iPhone 17 Pro","os":"iOS 27.2"},"hostNonce":"AAAA","extra":1}"#,
        )
        .unwrap();
        assert_eq!(h.device_id.as_deref(), Some("D"));
        assert_eq!(h.kind, Some(SessionKind::Screen));
        assert_eq!(h.host_nonce, Some(vec![0, 0, 0]));
        assert_eq!(h.device.unwrap().checked().kind, "iphone");
    }

    #[test]
    fn pair_response_one_time_is_optional() {
        let r = PairResponse {
            host_id: "H".into(),
            host_name: "PC".into(),
            device_id: "D".into(),
            device_secret: vec![1; 32],
            routes: HostRoutes { tailcat_address: Some("tc".into()), tailscale_endpoint: None },
            port: 7300,
            hosts_terminal: Some(false),
            hosts_screen: None,
            device: None,
            one_time: None,
        };
        let s = serde_json::to_string(&r).unwrap();
        assert!(!s.contains("oneTime") && s.contains(r#""deviceID":"D""#) && !s.contains("tailscaleEndpoint"));
        let r = PairResponse { one_time: Some(true), ..r };
        assert!(serde_json::to_string(&r).unwrap().contains(r#""oneTime":true"#));
    }

    #[test]
    fn device_info_keeps_only_plain_text() {
        let d = DeviceInfo { kind: "toaster".into(), model: Some("<b>Mac</b>\n".into()), os: Some("  ".into()) };
        assert_eq!(d.checked(), DeviceInfo { kind: String::new(), model: Some("bMacb".into()), os: None });
    }
}
