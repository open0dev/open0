// SPDX-License-Identifier: Apache-2.0
//! The real library over the network. Needs a built library:
//!
//!   TAILCAT_LIB=/path/to/libtailcat.(dylib|dll) cargo test -p open0-tailcat -- --ignored
//!
//! On Windows the test binary needs the compatibility manifest (see build.rs): without it the
//! library's Go code sees an old Windows version and panics.

use open0_tailcat::*;
use std::path::Path;

#[test]
#[ignore]
fn starts_a_server() {
    load(std::env::var_os("TAILCAT_LIB").as_deref().map(Path::new)).unwrap();
    let keys = generate_keys().unwrap();
    assert!(keys.public_key.starts_with("nodekey:"));
    let throwaway = generate_keys().unwrap();
    let server = Server::new(&ServerConfig {
        private_key: Some(keys.private_key),
        preshared_key: Some(keys.preshared_key),
        allowed_clients: Some(vec![throwaway.public_key]),
        ..Default::default()
    })
    .unwrap();
    let listener = server.listen(7300).unwrap();
    server.start().unwrap();
    let address = server.address().unwrap();
    assert!(parse_address(&address).unwrap().get("region_id").is_some());
    server.close();
    assert!(listener.accept().is_err());
}
