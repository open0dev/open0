// SPDX-License-Identifier: Apache-2.0
//! Base64 as Swift writes it: `Data` in JSON is standard base64 with padding (Foundation's
//! `JSONEncoder` default), and pairing links use unpadded base64url.

use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use serde::{Deserialize, Deserializer, Serializer};

pub fn url_encode(bytes: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(bytes)
}

/// Accepts padded or unpadded base64url, like `Data(base64URLEncoded:)`.
pub fn url_decode(s: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(s.trim_end_matches('=')).ok()
}

/// `#[serde(with = "b64::data")]` for a `Vec<u8>` that Swift sees as `Data`.
pub mod data {
    use super::*;

    pub fn serialize<S: Serializer>(v: &[u8], s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(&STANDARD.encode(v))
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Vec<u8>, D::Error> {
        let s = String::deserialize(d)?;
        STANDARD.decode(s).map_err(serde::de::Error::custom)
    }
}

/// The same for `Data?`. Use with `#[serde(default, skip_serializing_if = "Option::is_none")]`.
pub mod opt_data {
    use super::*;

    pub fn serialize<S: Serializer>(v: &Option<Vec<u8>>, s: S) -> Result<S::Ok, S::Error> {
        match v {
            Some(b) => s.serialize_str(&STANDARD.encode(b)),
            None => s.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<Option<Vec<u8>>, D::Error> {
        match Option::<String>::deserialize(d)? {
            Some(s) => STANDARD.decode(s).map(Some).map_err(serde::de::Error::custom),
            None => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn url_round_trip() {
        let bytes = [0u8, 1, 2, 0xfb, 0xff];
        let s = url_encode(&bytes);
        assert!(!s.contains('=') && !s.contains('+') && !s.contains('/'));
        assert_eq!(url_decode(&s).unwrap(), bytes);
        assert_eq!(url_decode("AAEC-_8=").unwrap(), [0, 1, 2, 0xfb, 0xff]);
    }
}
