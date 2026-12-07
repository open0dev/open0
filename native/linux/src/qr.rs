// SPDX-License-Identifier: Apache-2.0
//! A QR code drawn with half blocks, black on white whatever the terminal's colours, so phone
//! cameras read it on dark themes too.

use qrcode::render::unicode::Dense1x2;
use qrcode::{EcLevel, QrCode};

pub fn draw(text: &str, color: bool) -> Option<String> {
    let code = QrCode::with_error_correction_level(text.as_bytes(), EcLevel::L).ok()?;
    let art = code.render::<Dense1x2>().quiet_zone(true).build();
    if !color {
        return Some(art);
    }
    Some(art.lines().map(|l| format!("\x1b[30;107m{l}\x1b[0m\n")).collect())
}

#[cfg(test)]
mod tests {
    #[test]
    fn draws_a_pairing_link() {
        let art = super::draw("porthole://pair?v=1&name=box&port=7300&t=AAAA", false).unwrap();
        assert!(art.lines().count() > 10 && art.contains('█'));
    }
}
