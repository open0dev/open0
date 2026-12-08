// SPDX-License-Identifier: Apache-2.0
//! The pairing link: `porthole://pair?v=1&name=…&port=…&t=<token b64url>&tc=<pairing tailcat addr>[&ts=…]`.
//! This host only makes Tailcat links, so `tc` and `t` are always there.

use crate::b64;

/// The web page that opens a pairing link: `https://open0.dev/pair#<the porthole://pair query>`.
/// Messaging apps make it tappable (they don't for `porthole://`), and the part after `#` never
/// reaches the server.
pub const WEB_PAIR: &str = "https://open0.dev/pair#";

/// `porthole://pair?…` → `https://open0.dev/pair#…`, with the query unchanged.
pub fn web_link(app_link: &str) -> Option<String> {
    let rest = app_link.trim().strip_prefix("porthole://pair")?;
    let query = rest.strip_prefix('/').unwrap_or(rest).strip_prefix('?')?;
    Some(format!("{WEB_PAIR}{query}"))
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PairingInvite {
    pub host_name: String,
    pub port: u16,
    pub token: Option<Vec<u8>>,
    pub pairing_tailcat_address: Option<String>,
    pub tailscale_endpoint: Option<String>,
}

impl PairingInvite {
    pub fn url(&self) -> String {
        let mut s = format!(
            "porthole://pair?v={}&name={}&port={}",
            crate::PROTOCOL_VERSION,
            escape(&self.host_name),
            self.port
        );
        if let Some(t) = &self.token {
            s += &format!("&t={}", b64::url_encode(t));
        }
        if let Some(tc) = &self.pairing_tailcat_address {
            s += &format!("&tc={}", escape(tc));
        }
        if let Some(ts) = &self.tailscale_endpoint {
            s += &format!("&ts={}", escape(ts));
        }
        s
    }

    /// Same rules as `PairingInvite(url:)` in Swift. `+` is a plus, not a space, as in `URLComponents`.
    pub fn parse(text: &str) -> Option<Self> {
        let rest = text.trim().strip_prefix("porthole://pair")?;
        let query = rest.strip_prefix('/').unwrap_or(rest).strip_prefix('?')?;
        let mut items = Vec::new();
        for part in query.split('&') {
            let (k, v) = part.split_once('=').unwrap_or((part, ""));
            items.push((unescape(k)?, unescape(v)?));
        }
        let value = |name: &str| items.iter().find(|(k, _)| k == name).map(|(_, v)| v.clone());
        let host_name = value("name")?;
        let port: u16 = value("port")?.parse().ok()?;
        let (tc, ts) = (value("tc"), value("ts"));
        if tc.is_none() && ts.is_none() {
            return None;
        }
        let token = match value("t") {
            Some(t) => {
                let t = b64::url_decode(&t)?;
                if t.len() < 16 {
                    return None;
                }
                Some(t)
            }
            None => None,
        };
        if tc.is_some() && token.is_none() {
            return None; // Tailcat pairing needs the token
        }
        Some(Self { host_name, port, token, pairing_tailcat_address: tc, tailscale_endpoint: ts })
    }
}

/// Percent-encodes everything but RFC 3986 unreserved characters.
fn escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-._~".contains(&b) {
            out.push(b as char);
        } else {
            out += &format!("%{b:02X}");
        }
    }
    out
}

fn unescape(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            let hex = std::str::from_utf8(bytes.get(i + 1..i + 3)?).ok()?;
            out.push(u8::from_str_radix(hex, 16).ok()?);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn invite() -> PairingInvite {
        PairingInvite {
            host_name: "Dad's PC & co+1".into(),
            port: 7300,
            token: Some((0..24).collect()),
            pairing_tailcat_address: Some("tc1abc/def=".into()),
            tailscale_endpoint: None,
        }
    }

    #[test]
    fn round_trips() {
        let i = invite();
        assert_eq!(PairingInvite::parse(&i.url()), Some(i));
    }

    #[test]
    fn reads_what_swift_writes() {
        // URLComponents leaves '+', '/' and '\'' alone and escapes '&', '=' and spaces.
        // (Built at run time so the leak check doesn't take it for a real pairing link.)
        let token = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYX";
        let swift = format!("porthole://pair?v=1&name=Dad's%20PC%20%26%20co+1&port=7300&t={token}&tc=tc1abc/def%3D");
        assert_eq!(PairingInvite::parse(&swift), Some(invite()));
    }

    #[test]
    fn web_link_keeps_the_query() {
        let url = invite().url();
        let web = web_link(&url).unwrap();
        assert!(web.starts_with(WEB_PAIR));
        assert_eq!(&web[WEB_PAIR.len()..], &url["porthole://pair?".len()..]);
        assert_eq!(web_link("porthole://help?i=x"), None);
    }

    #[test]
    fn rejects_bad_links() {
        assert_eq!(PairingInvite::parse("porthole://help?i=x"), None);
        assert_eq!(PairingInvite::parse("porthole://pair?v=1&name=A&port=7300&tc=x"), None); // no token
        assert_eq!(PairingInvite::parse("porthole://pair?v=1&name=A&port=7300&tc=x&t=AAAA"), None); // short token
        assert_eq!(PairingInvite::parse("porthole://pair?v=1&name=A&port=99999&ts=x"), None);
        assert_eq!(PairingInvite::parse("porthole://pair?v=1&name=A&port=7300"), None);
        assert_eq!(PairingInvite::parse("porthole://pair?v=1&name=%ZZ&port=7300&ts=x"), None);
    }
}
