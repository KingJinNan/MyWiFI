use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::ffi::{CStr, CString, c_char};
use std::net::{IpAddr, Ipv4Addr};

#[derive(Default, Clone, Debug, PartialEq, Deserialize, Serialize)]
struct Profile {
    ip: String,
    mask: String,
    gateway: String,
    dns: String,
}

impl Profile {
    fn fill_missing(mut self, fallback: &Self) -> Self {
        for (field, other) in [
            (&mut self.ip, &fallback.ip),
            (&mut self.mask, &fallback.mask),
            (&mut self.gateway, &fallback.gateway),
            (&mut self.dns, &fallback.dns),
        ] {
            if field.is_empty() {
                field.clone_from(other);
            }
        }
        self
    }

    fn fixed(self) -> Result<Value, &'static str> {
        let ip = host(&self.ip).ok_or("请填写有效的 Wi-Fi IPv4 地址。")?;
        let gateway = host(&self.gateway).ok_or("请填写有效的 IPv4 网关。")?;
        let mask: Ipv4Addr = self
            .mask
            .trim()
            .parse()
            .map_err(|_| "请填写点分十进制子网掩码。")?;
        let mask_bits = u32::from(mask);
        let prefix = mask_bits.leading_ones();
        if !(1..=31).contains(&prefix) || mask_bits.count_ones() != prefix {
            return Err("子网掩码须连续，并为本机和网关留出地址。");
        }
        let net = u32::from(ip) & mask_bits;
        if u32::from(gateway) & mask_bits != net || gateway == ip {
            return Err("网关和本机应在同一子网，且使用不同的地址。");
        }
        if prefix < 31
            && [ip, gateway]
                .iter()
                .any(|a| [net, net | !mask_bits].contains(&u32::from(*a)))
        {
            return Err("本机和网关都需要可用的主机地址，不能填写网络地址或广播地址。");
        }

        let mut servers = Vec::new();
        for token in self
            .dns
            .split(|c: char| c.is_whitespace() || matches!(c, ',' | '，' | ';' | '；'))
        {
            if token.is_empty() {
                continue;
            }
            let server =
                dns_address(token).ok_or("DNS 须填写 IPv4 或 IPv6 地址，多个地址用逗号分隔。")?;
            if !servers.contains(&server) {
                servers.push(server);
            }
        }
        if servers.is_empty() {
            return Err("固定配置至少需要一个 DNS 地址。");
        }
        let profile = Self {
            ip: ip.to_string(),
            mask: mask.to_string(),
            gateway: gateway.to_string(),
            dns: servers.join(", "),
        };
        Ok(json!({
            "profile": profile,
            "ipv4": {"ConfigMethod": "Manual", "Addresses": [ip], "SubnetMasks": [mask], "Router": gateway},
            "dns": servers,
        }))
    }
}

fn host(s: &str) -> Option<Ipv4Addr> {
    let ip: Ipv4Addr = s.trim().parse().ok()?;
    (matches!(ip.octets()[0], 1..=126 | 128..=223)).then_some(ip)
}

fn dns_address(s: &str) -> Option<String> {
    let (addr, zone) = s.split_once('%').map_or((s, None), |(a, z)| (a, Some(z)));
    let ip: IpAddr = addr.parse().ok()?;
    if ip.is_unspecified() || ip.is_multicast() {
        return None;
    }
    if let IpAddr::V4(v4) = ip
        && !matches!(v4.octets()[0], 1..=223)
    {
        return None;
    }
    match zone {
        None => Some(ip.to_string()),
        Some(z)
            if matches!(ip, IpAddr::V6(v6) if v6.is_unicast_link_local())
                && !z.is_empty()
                && z.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-')) =>
        {
            Some(format!("{ip}%{z}"))
        }
        _ => None,
    }
}

#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "lowercase")]
enum Request {
    Inspect {
        method: String,
        configured: Profile,
        live: Profile,
        saved: Option<Box<Profile>>,
    },
    Automatic,
    Fixed {
        profile: Profile,
    },
}

fn process(request: Request) -> Result<Value, &'static str> {
    match request {
        Request::Inspect {
            method,
            configured,
            live,
            saved,
        } => {
            let auto = method == "DHCP" && configured.dns.is_empty();
            let mode = match method.as_str() {
                "DHCP" if auto => "自动获取",
                "DHCP" => "DHCP 地址 · 手动 DNS",
                "Manual" => "固定地址",
                _ => "其他 IPv4 配置",
            };
            let current = if method == "Manual" {
                configured.fill_missing(&live)
            } else {
                // DHCP owns the address, mask and router. A manual DNS override still wins.
                Profile {
                    dns: configured.dns,
                    ..Default::default()
                }
                .fill_missing(&live)
            };
            let draft = saved.as_deref().unwrap_or(&current);
            Ok(json!({"auto":auto,"mode":mode,"current":current,"draft":draft}))
        }
        Request::Automatic => Ok(json!({"ipv4":{"ConfigMethod":"DHCP"},"dns":[]})),
        Request::Fixed { profile } => profile.fixed(),
    }
}

/// The caller supplies a NUL-terminated UTF-8 request and releases the reply with mywifi_free.
/// # Safety
/// A non-null request must remain readable until its terminator.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mywifi_request(request: *const c_char) -> *mut c_char {
    let result = if request.is_null() {
        Err("缺少请求。")
    } else {
        let bytes = unsafe { CStr::from_ptr(request) }.to_bytes();
        serde_json::from_slice(bytes)
            .map_err(|_| "配置格式无效。")
            .and_then(process)
    };
    let json = result.unwrap_or_else(|e| json!({"error":e})).to_string();
    CString::new(json).expect("JSON escapes NUL").into_raw()
}

/// # Safety
/// Pass only an outstanding pointer returned by mywifi_request, once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mywifi_free(reply: *mut c_char) {
    if !reply.is_null() {
        drop(unsafe { CString::from_raw(reply) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Profile {
        Profile {
            ip: "192.0.2.8".into(),
            mask: "255.255.255.0".into(),
            gateway: "192.0.2.1".into(),
            dns: "192.0.2.1，2001:db8::53 192.0.2.1".into(),
        }
    }

    #[test]
    fn normalizes_and_keeps_resolver_order() {
        let p = sample().fixed().unwrap();
        assert_eq!(p["dns"], json!(["192.0.2.1", "2001:db8::53"]));
        assert_eq!(p["ipv4"]["Router"], "192.0.2.1");
        assert_eq!(dns_address("fe80::1%en0").as_deref(), Some("fe80::1%en0"));
    }

    #[test]
    fn rejects_invalid_hosts_masks_and_dns() {
        for (ip, mask, gw) in [
            ("192.0.2.0", "255.255.255.0", "192.0.2.1"),
            ("192.0.2.7", "255.0.255.0", "192.0.2.1"),
            ("192.0.2.7", "255.255.255.0", "192.0.3.1"),
            ("192.0.2.7", "255.255.255.0", "192.0.2.255"),
            ("192.0.2.7", "255.255.255.0", "192.0.2.7"),
        ] {
            assert!(
                Profile {
                    ip: ip.into(),
                    mask: mask.into(),
                    gateway: gw.into(),
                    ..sample()
                }
                .fixed()
                .is_err()
            );
        }
        for dns in [
            "",
            "example.com",
            "0.0.0.0",
            "ff02::1",
            "fe80::1%",
            "1.2.3.4%en0",
        ] {
            assert!(
                Profile {
                    dns: dns.into(),
                    ..sample()
                }
                .fixed()
                .is_err()
            );
        }
        assert!(
            Profile {
                mask: "255.255.255.254".into(),
                gateway: "192.0.2.9".into(),
                ..sample()
            }
            .fixed()
            .is_ok()
        );
    }

    #[test]
    fn prefers_saved_draft_over_dhcp_values() {
        let saved = Profile {
            ip: "192.0.2.80".into(),
            ..sample()
        };
        let view = process(Request::Inspect {
            method: "DHCP".into(),
            configured: Profile::default(),
            live: sample(),
            saved: Some(Box::new(saved)),
        })
        .unwrap();
        assert_eq!(view["draft"]["ip"], "192.0.2.80");
        assert_eq!(view["current"]["ip"], "192.0.2.8");
        assert_eq!(view["auto"], true);
    }

    #[test]
    fn recognizes_mixed_mode_and_prefills_first_draft() {
        let view = process(Request::Inspect {
            method: "DHCP".into(),
            configured: Profile {
                dns: "::1".into(),
                ..sample()
            },
            live: Profile::default(),
            saved: None,
        })
        .unwrap();
        assert_eq!(view["auto"], false);
        assert_eq!(view["draft"]["ip"], "");
        assert_eq!(view["draft"]["dns"], "::1");
        assert_eq!(view["current"], view["draft"]);
    }

    #[test]
    fn uses_configured_manual_address_even_when_offline() {
        let view = process(Request::Inspect {
            method: "Manual".into(),
            configured: sample(),
            live: Profile::default(),
            saved: None,
        })
        .unwrap();
        assert_eq!(view["draft"]["ip"], "192.0.2.8");
        assert_eq!(view["auto"], false);
        assert_eq!(
            process(Request::Automatic).unwrap(),
            json!({"ipv4":{"ConfigMethod":"DHCP"},"dns":[]})
        );
    }
}
