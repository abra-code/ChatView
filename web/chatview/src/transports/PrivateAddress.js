// Tells an address on this machine or in a private network from a public one, for the transports that would send a secret to
// it without encryption. A port of ChatHost.swift of the ChatView package.
//
// It takes a URL object, whose parser has brought the host into one form: small letters, IPv4 as four decimal numbers, IPv6
// as short as it can be. "0177.0.0.1" and "127.1" are 127.0.0.1 here, and that is where the browser connects to. Each
// pattern covers the whole host, as anybody can register "127.0.0.1.example.com". What no pattern knows is public.

const PRIVATE_HOSTS = [
    /^(?:.+\.)?localhost$/,
    /^.+\.local$/,
    /^(?:127|10)(?:\.\d+){3}$/,
    /^(?:192\.168|169\.254)(?:\.\d+){2}$/,
    /^172\.(?:1[6-9]|2\d|3[01])(?:\.\d+){2}$/,
    /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])(?:\.\d+){2}$/, // shared addresses, as Tailscale gives them
    /^\[::1\]$/,
    /^\[f[cd][0-9a-f]{2}:.*\]$/, // fc00::/7, unique in a local network
    /^\[fe[89ab][0-9a-f]:.*\]$/, // fe80::/10, of one link
];

export function isPrivateAddress(url) {
    const host = url.hostname.replace(/\.$/, ""); // "mac.local." is the same name as "mac.local"
    return PRIVATE_HOSTS.some((pattern) => pattern.test(host));
}
