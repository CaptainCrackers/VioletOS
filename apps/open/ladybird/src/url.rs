//! URL parsing, validation, resolution, SSRF host classification, tracking
//! parameter stripping, and form encoding.
//!
//! Strict allowlist: `http://` and `https://` only. Control characters (CRLF,
//! NUL, C0, DEL), credentials-in-URL (`user:pass@host`), backslashes in
//! authority, and invalid ports are rejected.
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::str::FromStr;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Url {
    pub https: bool,
    /// Normalized lowercase host (bracketed if IPv6), with ":port" if explicit.
    pub authority: String,
    /// Path and optional query, always starting with '/'.
    pub path: String,
    pub fragment: Option<String>,
}

impl Url {
    pub fn parse(text: &str) -> Option<Url> {
        let text = trim_ascii_spaces(text);
        if text.is_empty() || has_control_or_nul(text) {
            return None;
        }
        let (https, rest) = if let Some(r) = strip_prefix_ignore_case(text, "https://") {
            (true, r)
        } else if let Some(r) = strip_prefix_ignore_case(text, "http://") {
            (false, r)
        } else {
            return None;
        };
        let (rest, fragment) = match rest.split_once('#') {
            Some((r, f)) => (r, Some(f.to_string())),
            None => (rest, None),
        };
        let end = rest.find(['/', '?']).unwrap_or(rest.len());
        let raw_authority = &rest[..end];
        let authority = validate_authority(raw_authority)?;
        let mut path = rest[end..].to_string();
        if !path.starts_with('/') {
            path.insert(0, '/');
        }
        Some(Url {
            https,
            authority,
            path: encode(&remove_dot_segments(&path)),
            fragment,
        })
    }

    /// Returns the host suitable for `TcpStream::connect` and TLS SNI
    /// (unbracketed for IPv6 literals, without `:port`).
    pub fn host(&self) -> &str {
        if let Some(rest) = self.authority.strip_prefix('[') {
            if let Some(end) = rest.find(']') {
                return &rest[..end];
            }
        }
        self.authority
            .rsplit_once(':')
            .filter(|(_, p)| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()))
            .map_or(&self.authority, |(h, _)| h)
    }

    pub fn port(&self) -> u16 {
        let default = if self.https { 443 } else { 80 };
        if let Some(rest) = self.authority.strip_prefix('[') {
            if let Some((_, after)) = rest.split_once(']') {
                return after
                    .strip_prefix(':')
                    .and_then(|p| p.parse::<u16>().ok())
                    .filter(|&p| p > 0)
                    .unwrap_or(default);
            }
            return default;
        }
        self.authority
            .rsplit_once(':')
            .and_then(|(_, p)| p.parse::<u16>().ok())
            .filter(|&p| p > 0)
            .unwrap_or(default)
    }

    /// Tuple identifying the security origin `(https, host, port)`.
    pub fn origin(&self) -> (bool, &str, u16) {
        (self.https, self.host(), self.port())
    }

    pub fn same_origin(&self, other: &Url) -> bool {
        self.origin() == other.origin()
    }

    /// Returns true if this URL's host is loopback, RFC1918 private,
    /// link-local, unspecified, or a `.local`/`.localhost`/`.internal` name.
    pub fn is_private_or_local_host(&self) -> bool {
        is_private_or_local_host(self.host())
    }

    /// The complete address, including an anchor when sharing a deep link.
    pub fn address(&self) -> String {
        let mut address = self.document();
        if let Some(fragment) = &self.fragment {
            address.push('#');
            address.push_str(fragment);
        }
        address
    }

    /// The URL without its fragment.
    pub fn document(&self) -> String {
        format!(
            "{}://{}{}",
            if self.https { "https" } else { "http" },
            self.authority,
            self.path
        )
    }

    /// Resolve a link or redirect target against this URL.
    pub fn join(&self, href: &str) -> Option<Url> {
        let href = trim_ascii_spaces(href);
        if has_control_or_nul(href) {
            return None;
        }
        if href.is_empty() {
            return Some(Url { fragment: None, ..self.clone() });
        }
        // Reject backslash-based scheme/authority confusion (`\\evil.com`, `/\evil.com`).
        if href.starts_with('\\') || href.starts_with("/\\") {
            return None;
        }
        // Check for an explicit scheme before any path/query/fragment delimiter.
        let delim = href.find(['/', '?', '#']).unwrap_or(href.len());
        if let Some(colon) = href[..delim].find(':') {
            if colon == 0 {
                return None;
            }
            let scheme_part = &href[..colon];
            if scheme_part.bytes().next().is_some_and(|b| b.is_ascii_alphabetic())
                && scheme_part
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
            {
                let scheme = scheme_part.to_ascii_lowercase();
                if (scheme == "http" || scheme == "https") && href[colon..].starts_with("://") {
                    return Url::parse(href);
                }
                return None;
            }
        }
        let origin = format!("{}://{}", if self.https { "https" } else { "http" }, self.authority);
        if let Some(rest) = href.strip_prefix("//") {
            if rest.is_empty() || rest.starts_with('/') || rest.starts_with('\\') {
                return None;
            }
            return Url::parse(&format!("{}://{rest}", if self.https { "https" } else { "http" }));
        }
        if let Some(fragment) = href.strip_prefix('#') {
            return Some(Url {
                fragment: Some(fragment.to_string()),
                ..self.clone()
            });
        }
        let base_path = self.path.split('?').next().unwrap_or("/");
        let path = if href.starts_with('/') {
            href.to_string()
        } else if href.starts_with('?') {
            format!("{base_path}{href}")
        } else {
            let dir = &base_path[..base_path.rfind('/').map_or(0, |i| i + 1)];
            format!("{dir}{href}")
        };
        Url::parse(&format!("{origin}{path}"))
    }

    /// Return a copy of this URL with known click-tracking query parameters removed,
    /// along with the number of parameters stripped.
    #[allow(dead_code)]
    pub fn without_tracking_params(&self) -> (Url, usize) {
        strip_tracking_params(self)
    }
}

fn trim_ascii_spaces(s: &str) -> &str {
    s.trim_matches(' ')
}

/// Returns true if `s` contains any ASCII C0 control char (0x00..=0x1F) or DEL (0x7F).
pub fn has_control_or_nul(s: &str) -> bool {
    s.bytes().any(|b| b < 0x20 || b == 0x7f)
}

/// Validates and normalizes `authority` (`host` or `host:port` or `[ipv6]` or `[ipv6]:port`).
/// Rejects userinfo (`@`), backslashes, whitespace, control characters, empty hosts, and bad ports.
fn validate_authority(raw: &str) -> Option<String> {
    if raw.is_empty()
        || raw.len() > 260
        || raw.bytes().any(|b| {
            b <= 0x20 || b >= 0x7f || matches!(b, b'@' | b'\\' | b'/' | b'?' | b'#' | b'%')
        })
    {
        return None;
    }

    // IPv6 literal: `[addr]` or `[addr]:port`
    if let Some(rest) = raw.strip_prefix('[') {
        let (addr_str, after) = rest.split_once(']')?;
        let ip = Ipv6Addr::from_str(addr_str).ok()?;
        let norm_ip = ip.to_string();
        if after.is_empty() {
            return Some(format!("[{norm_ip}]"));
        }
        let port_str = after.strip_prefix(':')?;
        let port = parse_valid_port(port_str)?;
        return Some(format!("[{norm_ip}]:{port}"));
    }

    // Reject stray brackets.
    if raw.contains('[') || raw.contains(']') {
        return None;
    }

    let (host_raw, port_opt) = match raw.split_once(':') {
        Some((h, p)) => {
            // Multiple colons outside brackets is invalid.
            if p.contains(':') {
                return None;
            }
            (h, Some(parse_valid_port(p)?))
        }
        None => (raw, None),
    };

    if host_raw.is_empty() || host_raw.len() > 253 {
        return None;
    }
    let host = host_raw.to_ascii_lowercase();
    if !is_valid_hostname(&host) {
        return None;
    }
    match port_opt {
        Some(port) => Some(format!("{host}:{port}")),
        None => Some(host),
    }
}

fn parse_valid_port(p: &str) -> Option<u16> {
    if p.is_empty() || p.len() > 5 || !p.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let port = p.parse::<u16>().ok()?;
    (port > 0).then_some(port)
}

fn is_valid_hostname(host: &str) -> bool {
    // Allow an optional single trailing dot (FQDN), but not bare "." or "..".
    let trimmed = host.strip_suffix('.').unwrap_or(host);
    if trimmed.is_empty() || trimmed.starts_with('.') {
        return false;
    }
    for label in trimmed.split('.') {
        if label.is_empty() || label.len() > 63 {
            return false;
        }
        if label.starts_with('-') || label.ends_with('-') {
            return false;
        }
        if !label
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
        {
            return false;
        }
    }
    true
}

/// Returns true if `host` refers to a loopback, private, link-local, or local-network host.
/// Also catches decimal/octal/hex and shortened IPv4 forms (e.g. `2130706433`, `0x7f000001`, `127.1`).
pub fn is_private_or_local_host(host: &str) -> bool {
    let h = host
        .trim_start_matches('[')
        .trim_end_matches(']')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    if h.is_empty() {
        return true;
    }
    if h == "localhost"
        || h.ends_with(".localhost")
        || h.ends_with(".local")
        || h.ends_with(".internal")
        || h.ends_with(".localdomain")
        || h == "localdomain"
        || h.ends_with(".home.arpa")
    {
        return true;
    }
    if let Ok(ip) = IpAddr::from_str(&h) {
        return is_private_or_local_ip(ip);
    }
    if let Some(v4) = parse_relaxed_ipv4(&h) {
        return is_private_or_local_ip(IpAddr::V4(v4));
    }
    false
}

/// Checks if an IP address is loopback, private, link-local, CGNAT, unspecified, or multicast.
/// Deliberately permits `198.18.0.0/15` because VioletOS's guest resolver uses it as stand-in IPs.
pub fn is_private_or_local_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => {
            let [a, b, _, _] = v4.octets();
            a == 0 // 0.0.0.0/8 unspecified
                || a == 10 // 10.0.0.0/8 private
                || (a == 100 && (b & 0xc0) == 64) // 100.64.0.0/10 CGNAT
                || a == 127 // 127.0.0.0/8 loopback
                || (a == 169 && b == 254) // 169.254.0.0/16 link-local / metadata
                || (a == 172 && (b & 0xf0) == 16) // 172.16.0.0/12 private
                || (a == 192 && b == 168) // 192.168.0.0/16 private
                || a >= 224 // multicast, reserved, broadcast
        }
        IpAddr::V6(v6) => {
            if v6.is_loopback() || v6.is_unspecified() {
                return true;
            }
            if let Some(v4) = v6.to_ipv4_mapped() {
                return is_private_or_local_ip(IpAddr::V4(v4));
            }
            let s = v6.segments();
            // IPv4-compatible ::a.b.c.d
            if s[0] == 0 && s[1] == 0 && s[2] == 0 && s[3] == 0 && s[4] == 0 && s[5] == 0 {
                let v4 = Ipv4Addr::from(((s[6] as u32) << 16) | (s[7] as u32));
                return is_private_or_local_ip(IpAddr::V4(v4));
            }
            (s[0] & 0xfe00) == 0xfc00 // fc00::/7 unique local
                || (s[0] & 0xffc0) == 0xfe80 // fe80::/10 link-local
                || (s[0] & 0xff00) == 0xff00 // ff00::/8 multicast
        }
    }
}

/// Parses inet_aton-style numeric IPv4 literals (1 to 4 parts in decimal, 0-octal, or 0x-hex)
/// so SSRF checks catch `2130706433`, `0x7f000001`, `127.1`, `0177.0.0.1`, etc.
fn parse_relaxed_ipv4(s: &str) -> Option<Ipv4Addr> {
    let parts: Vec<&str> = s.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return None;
    }
    let mut vals = [0u64; 4];
    for (i, part) in parts.iter().enumerate() {
        vals[i] = parse_aton_part(part)?;
    }
    let addr: u32 = match parts.len() {
        1 => u32::try_from(vals[0]).ok()?,
        2 => {
            if vals[0] > 0xff || vals[1] > 0x00ff_ffff {
                return None;
            }
            ((vals[0] as u32) << 24) | (vals[1] as u32)
        }
        3 => {
            if vals[0] > 0xff || vals[1] > 0xff || vals[2] > 0xffff {
                return None;
            }
            ((vals[0] as u32) << 24) | ((vals[1] as u32) << 16) | (vals[2] as u32)
        }
        4 => {
            if vals[0] > 0xff || vals[1] > 0xff || vals[2] > 0xff || vals[3] > 0xff {
                return None;
            }
            ((vals[0] as u32) << 24)
                | ((vals[1] as u32) << 16)
                | ((vals[2] as u32) << 8)
                | (vals[3] as u32)
        }
        _ => return None,
    };
    Some(Ipv4Addr::from(addr))
}

fn parse_aton_part(s: &str) -> Option<u64> {
    if s.is_empty() {
        return None;
    }
    if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        if hex.is_empty() {
            return None;
        }
        u64::from_str_radix(hex, 16).ok()
    } else if s.len() > 1 && s.starts_with('0') {
        u64::from_str_radix(&s[1..], 8).ok()
    } else {
        s.parse::<u64>().ok()
    }
}

/// Known click-tracking query parameter keys stripped on navigation.
const TRACKING_PARAMS: &[&str] = &[
    "fbclid",
    "gclid",
    "dclid",
    "gbraid",
    "wbraid",
    "msclkid",
    "mc_eid",
    "mc_cid",
    "yclid",
    "igshid",
    "twclid",
    "ttclid",
    "_hsenc",
    "_hsmi",
    "mkt_tok",
    "oly_enc_id",
    "oly_anon_id",
    "vero_id",
    "s_cid",
    "wickedid",
    "rb_clickid",
    "epik",
    "sccid",
];

fn is_tracking_param(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    lower.starts_with("utm_") || TRACKING_PARAMS.contains(&lower.as_str())
}

/// Strip common click-tracking query parameters without disturbing normal parameters
/// such as `?q=...` or `?from=first`.
pub fn strip_tracking_params(url: &Url) -> (Url, usize) {
    let Some((base, query)) = url.path.split_once('?') else {
        return (url.clone(), 0);
    };
    let mut kept = Vec::new();
    let mut stripped = 0usize;
    for pair in query.split('&') {
        let key = pair.split_once('=').map_or(pair, |(k, _)| k);
        if !key.is_empty() && is_tracking_param(key) {
            stripped += 1;
        } else {
            kept.push(pair);
        }
    }
    if stripped == 0 {
        return (url.clone(), 0);
    }
    let new_path = if kept.is_empty() {
        base.to_string()
    } else {
        format!("{base}?{}", kept.join("&"))
    };
    (Url { path: new_path, ..url.clone() }, stripped)
}

/// Percent-encode a single component according to `application/x-www-form-urlencoded`.
pub fn form_encode_component(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'*' => {
                out.push(b as char);
            }
            b' ' => out.push('+'),
            _ => {
                const HEX: &[u8; 16] = b"0123456789ABCDEF";
                out.push('%');
                out.push(HEX[(b >> 4) as usize] as char);
                out.push(HEX[(b & 0x0f) as usize] as char);
            }
        }
    }
    out
}

/// Encode key/value pairs as `application/x-www-form-urlencoded`.
pub fn form_encode<K: AsRef<str>, V: AsRef<str>>(params: &[(K, V)]) -> String {
    let mut out = String::new();
    for (i, (k, v)) in params.iter().enumerate() {
        if i > 0 {
            out.push('&');
        }
        out.push_str(&form_encode_component(k.as_ref()));
        out.push('=');
        out.push_str(&form_encode_component(v.as_ref()));
    }
    out
}

/// Build a GET form submission URL from the current page `base`, the form's `action`
/// attribute (empty string submits to `base`), and the submitted form `fields`.
pub fn build_get_form_url<K: AsRef<str>, V: AsRef<str>>(
    base: &Url,
    action: &str,
    fields: &[(K, V)],
) -> Option<Url> {
    let target = if action.trim().is_empty() {
        Url { fragment: None, ..base.clone() }
    } else {
        base.join(action)?
    };
    let path_only = target.path.split('?').next().unwrap_or("/");
    let encoded = form_encode(fields);
    let path = if encoded.is_empty() {
        path_only.to_string()
    } else {
        format!("{path_only}?{encoded}")
    };
    Some(Url {
        path,
        fragment: None,
        ..target
    })
}

/// Interpret text typed into the address bar:
/// - Explicit `http://` or `https://` -> `(url, false)`
/// - Disallowed explicit schemes (`javascript:`, `file:`, `data:`, `ftp:`, etc.) -> `None`
/// - Bare `localhost` / IP literal -> `http://...` with `upgraded = false`
/// - Bare domain (e.g. `example.com` or `en.m.wikipedia.org/wiki/html`) -> `https://...` with `upgraded = true`
/// - Anything else -> DuckDuckGo Lite search URL with `upgraded = false`
pub fn interpret_address(text: &str) -> Option<(Url, bool)> {
    let t = trim_ascii_spaces(text);
    if t.is_empty() || has_control_or_nul(t) {
        return None;
    }
    if let Some(u) = Url::parse(t) {
        return Some((u, false));
    }
    // Reject explicit non-http(s) schemes like `javascript:alert(1)`, `file:///etc/passwd`, `data:...`.
    let first_delim = t.find(['/', '?', '#', ' ']).unwrap_or(t.len());
    if let Some(colon) = t[..first_delim].find(':') {
        let before = &t[..colon];
        let after = &t[colon + 1..];
        let looks_like_port = !after.is_empty()
            && after
                .split(['/', '?', '#'])
                .next()
                .is_some_and(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit()));
        if !looks_like_port
            && !before.is_empty()
            && before.bytes().next().is_some_and(|b| b.is_ascii_alphabetic())
            && before
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
        {
            return None;
        }
    }
    if !t.contains(' ') {
        let host_part = t.split(['/', '?', '#']).next().unwrap_or("");
        let looks_like_local = host_part.eq_ignore_ascii_case("localhost")
            || host_part.to_ascii_lowercase().starts_with("localhost:")
            || host_part.starts_with('[')
            || host_part
                .split(':')
                .next()
                .is_some_and(|h| Ipv4Addr::from_str(h).is_ok());
        if looks_like_local {
            if let Some(u) = Url::parse(&format!("http://{t}")) {
                return Some((u, false));
            }
        } else if host_part.contains('.') {
            if let Some(u) = Url::parse(&format!("https://{t}")) {
                return Some((u, true));
            }
        }
    }
    let query = form_encode_component(t);
    Url::parse(&format!("https://lite.duckduckgo.com/lite/?q={query}")).map(|u| (u, false))
}

/// Unwrap DuckDuckGo outbound redirect wrapper URLs (`duckduckgo.com/l/?uddg=...`)
/// into their direct `http(s)` destination so search-result taps show the real host
/// immediately, route directly via Live-First, and save a full redirect round-trip.
/// Rejects non-http(s), malformed, or private/local unwrapped targets.
pub fn unwrap_redirect_url(url: Url) -> Url {
    let host = url.host().to_ascii_lowercase();
    if host != "duckduckgo.com" && !host.ends_with(".duckduckgo.com") {
        return url;
    }
    let Some((path_only, query)) = url.path.split_once('?') else {
        return url;
    };
    if path_only != "/l" && path_only != "/l/" {
        return url;
    }
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=')
            && k == "uddg"
            && !v.is_empty()
        {
            if let Some(decoded) = percent_decode_utf8(v)
                && let Some(target) = Url::parse(&decoded)
                && !target.is_private_or_local_host()
            {
                return target;
            }
            break;
        }
    }
    url
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn percent_decode_utf8(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).ok()
}

fn strip_prefix_ignore_case<'a>(text: &'a str, prefix: &str) -> Option<&'a str> {
    (text.len() >= prefix.len()
        && text.is_char_boundary(prefix.len())
        && text[..prefix.len()].eq_ignore_ascii_case(prefix))
    .then(|| &text[prefix.len()..])
}

/// RFC 3986 section 5.2.4, applied to the path but not the query.
fn remove_dot_segments(path: &str) -> String {
    let (path, query) = match path.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (path, None),
    };
    let mut out: Vec<&str> = Vec::new();
    let segments: Vec<&str> = path.split('/').skip(1).collect();
    for (i, s) in segments.iter().enumerate() {
        let last = i + 1 == segments.len();
        match *s {
            "." => {
                if last {
                    out.push("");
                }
            }
            ".." => {
                out.pop();
                if last {
                    out.push("");
                }
            }
            s => out.push(s),
        }
    }
    let mut result = format!("/{}", out.join("/"));
    if let Some(q) = query {
        result.push('?');
        result.push_str(q);
    }
    result
}

/// Percent-encode what may not appear in a request line.
fn encode(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for b in path.bytes() {
        if b <= 0x20 || b >= 0x7f || b == b'"' || b == b'<' || b == b'>' || b == b'`' {
            out.push_str(&format!("%{b:02X}"));
        } else {
            out.push(b as char);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_links() {
        let base = Url::parse("https://example.com/a/b/c.html?x=1").unwrap();
        let j = |h: &str| base.join(h).map(|u| u.document());
        assert_eq!(j("d.html").as_deref(), Some("https://example.com/a/b/d.html"));
        assert_eq!(j("../d").as_deref(), Some("https://example.com/a/d"));
        assert_eq!(j("/e").as_deref(), Some("https://example.com/e"));
        assert_eq!(j("//other.org/f").as_deref(), Some("https://other.org/f"));
        assert_eq!(j("?y=2").as_deref(), Some("https://example.com/a/b/c.html?y=2"));
        assert_eq!(j("http://h:8080/p q").as_deref(), Some("http://h:8080/p%20q"));
        assert_eq!(j("mailto:x@y"), None);
        assert_eq!(base.join("#top").unwrap().fragment.as_deref(), Some("top"));
        let port = Url::parse("http://Localhost:8088").unwrap();
        assert_eq!((port.host(), port.port(), port.path.as_str()), ("localhost", 8088, "/"));
    }

    #[test]
    fn rejects_dangerous_schemes_and_injections() {
        let base = Url::parse("https://example.com/dir/page.html").unwrap();
        for bad in [
            "javascript:alert(1)",
            "JAVASCRIPT:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "ftp://files.example.com/a",
            "vbscript:msgbox(1)",
            "http:relative",
            "https:relative",
            "http:///evil.com",
            "///evil.com",
            "\\\\evil.com",
            "/\\evil.com",
            "https://trusted.com@evil.com/",
            "http://user:pass@example.com/",
            "http://example.com\r\nX-Injected: 1/",
            "http://example.com/foo\r\nBar: 1",
            "http://example.com/foo\0bar",
            "http://example.com:0/",
            "http://example.com:99999/",
            "http://example.com:abc/",
            "http://bad host.com/",
            "http://example.com\\@evil.com/",
        ] {
            assert!(Url::parse(bad).is_none(), "Url::parse should reject {bad:?}");
            assert!(base.join(bad).is_none(), "Url::join should reject {bad:?}");
        }
    }

    #[test]
    fn supports_ipv6_authorities() {
        let u = Url::parse("http://[::1]:8080/test").unwrap();
        assert_eq!(u.host(), "::1");
        assert_eq!(u.port(), 8080);
        assert_eq!(u.authority, "[::1]:8080");
        assert_eq!(u.document(), "http://[::1]:8080/test");
        assert!(u.is_private_or_local_host());

        let u2 = Url::parse("https://[2606:2800:220:1:248:1893:25c8:1946]/").unwrap();
        assert_eq!(u2.port(), 443);
        assert!(!u2.is_private_or_local_host());

        assert!(Url::parse("http://[::1]:0/").is_none());
        assert!(Url::parse("http://[not-ipv6]/").is_none());
    }

    #[test]
    fn classifies_private_and_local_hosts_for_ssrf() {
        for priv_host in [
            "127.0.0.1",
            "127.1",
            "127.0.1",
            "2130706433",
            "0x7f000001",
            "0177.0.0.1",
            "0.0.0.0",
            "10.0.0.1",
            "172.16.0.1",
            "172.31.255.254",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "::1",
            "[::1]",
            "::ffff:127.0.0.1",
            "fe80::1",
            "fc00::1",
            "localhost",
            "sub.localhost",
            "printer.local",
            "metadata.internal",
        ] {
            assert!(is_private_or_local_host(priv_host), "{priv_host} must be classified as private/local");
        }
        for pub_host in [
            "example.com",
            "info.cern.ch",
            "typed.test",
            "93.184.216.34",
            "172.15.0.1",
            "172.32.0.1",
            "198.18.0.5", // VioletOS stand-in DNS range must NOT be blocked
        ] {
            assert!(!is_private_or_local_host(pub_host), "{pub_host} must be classified as public");
        }
    }

    #[test]
    fn strips_tracking_params_without_breaking_normal_queries() {
        let u = Url::parse("https://example.com/article?utm_source=x&q=violetos&fbclid=abc&from=first&gclid=123").unwrap();
        let (clean, n) = strip_tracking_params(&u);
        assert_eq!(n, 3);
        assert_eq!(clean.document(), "https://example.com/article?q=violetos&from=first");

        let only_track = Url::parse("https://example.com/page?utm_medium=email&mc_eid=xyz").unwrap();
        let (clean2, n2) = strip_tracking_params(&only_track);
        assert_eq!(n2, 2);
        assert_eq!(clean2.document(), "https://example.com/page");

        let normal = Url::parse("http://info.cern.ch/hypertext/WWW/second.html?from=first").unwrap();
        let (clean3, n3) = strip_tracking_params(&normal);
        assert_eq!(n3, 0);
        assert_eq!(clean3, normal);

        // YouTube handles (`/@...`), watch `?v=...`, and search `?search_query=...` stay intact.
        for yt in [
            "https://www.youtube.com/@Veritasium/videos",
            "https://www.youtube.com/results?search_query=ladybird+browser",
            "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s",
        ] {
            let u = Url::parse(yt).expect(yt);
            let (clean, n) = strip_tracking_params(&u);
            assert_eq!(n, 0);
            assert_eq!(clean.document(), yt);
        }
    }

    #[test]
    fn encodes_forms_and_builds_get_urls() {
        assert_eq!(
            form_encode(&[("q", "hello world & more=1"), ("lang", "en-US")]),
            "q=hello+world+%26+more%3D1&lang=en-US"
        );
        let base = Url::parse("https://lite.duckduckgo.com/lite/?old=1").unwrap();
        let submitted = build_get_form_url(&base, "/lite/", &[("q", "violet os"), ("kl", "us-en")]).unwrap();
        assert_eq!(submitted.document(), "https://lite.duckduckgo.com/lite/?q=violet+os&kl=us-en");
    }

    #[test]
    fn interprets_address_bar_safely() {
        let (u, up) = interpret_address("example.com").unwrap();
        assert_eq!(u.document(), "https://example.com/");
        assert!(up);

        let (u, up) = interpret_address("http://typed.test/form").unwrap();
        assert_eq!(u.document(), "http://typed.test/form");
        assert!(!up);

        let (u, up) = interpret_address("localhost:8080/test").unwrap();
        assert_eq!(u.document(), "http://localhost:8080/test");
        assert!(!up);

        let (u, up) = interpret_address("violet os browser").unwrap();
        assert_eq!(u.document(), "https://lite.duckduckgo.com/lite/?q=violet+os+browser");
        assert!(!up);

        assert!(interpret_address("javascript:alert(1)").is_none());
        assert!(interpret_address("file:///etc/passwd").is_none());
        assert!(interpret_address("data:text/html,hi").is_none());
    }

    #[test]
    fn unwraps_duckduckgo_redirect_urls_safely() {
        let ddg = Url::parse(
            "https://duckduckgo.com/l/?uddg=https%3A%2F%2Fwww.ford.com%2Fsuvs%2Fbronco%2F%3Fref%3D1&rut=abc123",
        )
        .unwrap();
        assert_eq!(
            unwrap_redirect_url(ddg).document(),
            "https://www.ford.com/suvs/bronco/?ref=1"
        );

        let lite_ddg = Url::parse(
            "https://lite.duckduckgo.com/l/?kh=-1&uddg=https%3A%2F%2Fwww.tesla.com%2Fmodely",
        )
        .unwrap();
        assert_eq!(
            unwrap_redirect_url(lite_ddg).document(),
            "https://www.tesla.com/modely"
        );

        // Dangerous or private/local unwrapped targets must NOT be unwrapped.
        let bad_scheme = Url::parse("https://duckduckgo.com/l/?uddg=javascript%3Aalert(1)").unwrap();
        assert_eq!(
            unwrap_redirect_url(bad_scheme.clone()).document(),
            bad_scheme.document()
        );
        let local_target =
            Url::parse("https://duckduckgo.com/l/?uddg=http%3A%2F%2F127.0.0.1%3A7842%2Fhealth").unwrap();
        assert_eq!(
            unwrap_redirect_url(local_target.clone()).document(),
            local_target.document()
        );

        // Normal DDG search results and non-DDG `/l/` URLs remain untouched.
        let search = Url::parse("https://lite.duckduckgo.com/lite/?q=ford+bronco").unwrap();
        assert_eq!(unwrap_redirect_url(search.clone()), search);
        let other = Url::parse("https://example.com/l/?uddg=https%3A%2F%2Fford.com%2F").unwrap();
        assert_eq!(unwrap_redirect_url(other.clone()), other);
    }
}
