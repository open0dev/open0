// SPDX-License-Identifier: Apache-2.0
//! What this computer is, for the other end: its name and a `DeviceInfo` of kind `linux`.
//! Parsing is platform-free so it is tested everywhere; only reading the files is Linux's.

use open0_proto::DeviceInfo;

/// `PRETTY_NAME` from `/etc/os-release` ("Ubuntu 26.04 LTS"), else `NAME` and `VERSION_ID`.
pub fn distribution(os_release: &str) -> Option<String> {
    let field = |key: &str| {
        os_release.lines().find_map(|line| {
            let value = line.trim().strip_prefix(key)?.strip_prefix('=')?;
            let value = value.trim().trim_matches('"').trim_matches('\'').trim();
            (!value.is_empty()).then(|| value.to_string())
        })
    };
    field("PRETTY_NAME").or_else(|| {
        let name = field("NAME")?;
        Some(match field("VERSION_ID") {
            Some(v) => format!("{name} {v}"),
            None => name,
        })
    })
}

/// "Linux 6.17" from a kernel release such as "6.17.0-5-generic".
pub fn kernel(release: &str) -> Option<String> {
    let mut parts = release.trim().split(['.', '-']);
    let major = parts.next().filter(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()))?;
    match parts.next().filter(|p| p.chars().all(|c| c.is_ascii_digit()) && !p.is_empty()) {
        Some(minor) => Some(format!("Linux {major}.{minor}")),
        None => Some(format!("Linux {major}")),
    }
}

/// The device info this host sends, cleaned as the receiver will clean it.
pub fn device_info(os_release: &str, kernel_release: &str) -> DeviceInfo {
    DeviceInfo { kind: "linux".into(), model: distribution(os_release), os: kernel(kernel_release) }.checked()
}

#[cfg(unix)]
pub fn this_device() -> DeviceInfo {
    let read = |p: &str| std::fs::read_to_string(p).unwrap_or_default();
    let os_release = match read("/etc/os-release") {
        s if s.is_empty() => read("/usr/lib/os-release"),
        s => s,
    };
    device_info(&os_release, &read("/proc/sys/kernel/osrelease"))
}

/// The name people know this computer by: its host name, without the domain.
#[cfg(unix)]
pub fn host_name() -> String {
    let mut buf = [0u8; 256];
    let raw = if unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) } == 0 {
        let end = buf.iter().position(|b| *b == 0).unwrap_or(buf.len());
        String::from_utf8_lossy(&buf[..end]).into_owned()
    } else {
        String::new()
    };
    short_name(&raw)
}

/// "build-box.example.lan" → "build-box"; empty → "Linux computer".
pub fn short_name(raw: &str) -> String {
    let name: String = raw.trim().split('.').next().unwrap_or_default().chars().filter(|c| !c.is_control()).collect();
    if name.is_empty() {
        "Linux computer".into()
    } else {
        name
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn os_release() {
        let ubuntu = "NAME=\"Ubuntu\"\nVERSION_ID=\"26.04\"\nPRETTY_NAME=\"Ubuntu 26.04 LTS\"\nID=ubuntu\n";
        assert_eq!(distribution(ubuntu).as_deref(), Some("Ubuntu 26.04 LTS"));
        assert_eq!(distribution("NAME=Arch\n").as_deref(), Some("Arch"));
        assert_eq!(distribution("NAME='Debian'\nVERSION_ID=13\nPRETTY_NAME=\n").as_deref(), Some("Debian 13"));
        assert_eq!(distribution("ID=x\n"), None);
    }

    #[test]
    fn names() {
        assert_eq!(short_name("build-box.example.lan\n"), "build-box");
        assert_eq!(short_name(""), "Linux computer");
    }

    #[test]
    fn kernel_release() {
        assert_eq!(kernel("6.17.0-5-generic\n").as_deref(), Some("Linux 6.17"));
        assert_eq!(kernel("6-rc1").as_deref(), Some("Linux 6"));
        assert_eq!(kernel(""), None);
    }

    #[test]
    fn info_is_a_known_kind_and_plain_text() {
        let d = device_info("PRETTY_NAME=\"Fedora Linux 43 (Workstation Edition)\"", "6.17.1-300.fc43.x86_64");
        assert_eq!(d.kind, "linux");
        assert_eq!(d.model.as_deref(), Some("Fedora Linux 43 (Workstation Edition)"));
        assert_eq!(d.os.as_deref(), Some("Linux 6.17"));
    }
}
