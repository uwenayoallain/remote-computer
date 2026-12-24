const SECURITY_HEADERS = {
  "strict-transport-security": "max-age=31536000; includeSubDomains",
  "x-content-type-options": "nosniff",
  "x-frame-options": "DENY",
  "referrer-policy": "no-referrer",
  "x-robots-tag": "noindex, nofollow, noarchive",
  "cache-control": "no-store",
};

const TS_NET_HOST_RE =
  /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\.ts\.net$/i;

function buildHeaders(extra = {}) {
  return { ...SECURITY_HEADERS, ...extra };
}

function parseValidTargetOrigin(raw) {
  const cleaned = String(raw || "").trim().replace(/\/+$/, "");
  if (!cleaned) {
    return null;
  }

  let parsed;
  try {
    parsed = new URL(cleaned);
  } catch {
    return null;
  }

  if (parsed.protocol !== "https:") {
    return null;
  }
  if (parsed.username || parsed.password) {
    return null;
  }
  if (parsed.pathname !== "/" || parsed.search || parsed.hash) {
    return null;
  }
  if (!TS_NET_HOST_RE.test(parsed.hostname)) {
    return null;
  }

  return parsed.origin;
}

function normalizeSafePath(pathname) {
  const raw = String(pathname || "/");
  // Reject backslashes, encoded backslashes, or ASCII control characters
  if (/[\\\x00-\x1f\x7f]/.test(raw) || /%5c/i.test(raw)) {
    return null;
  }
  // Collapse leading slashes to prevent protocol-relative redirects (e.g. //evil.com)
  const collapsed = "/" + raw.replace(/^\/+/, "");
  if (collapsed.startsWith("//")) {
    return null;
  }
  return collapsed;
}

export default {
  async fetch(request, env) {
    if (request.method !== "GET" && request.method !== "HEAD") {
      return new Response("Method Not Allowed", {
        status: 405,
        headers: buildHeaders({
          allow: "GET, HEAD",
          "content-type": "text/plain; charset=utf-8",
        }),
      });
    }

    const incoming = new URL(request.url);

    if (incoming.pathname === "/robots.txt") {
      return new Response(
        request.method === "HEAD" ? null : "User-agent: *\nDisallow: /\n",
        {
          status: 200,
          headers: buildHeaders({
            "content-type": "text/plain; charset=utf-8",
          }),
        }
      );
    }

    const kvOrigin = env?.REDIRECT_KV ? await env.REDIRECT_KV.get("target_origin") : null;
    const validOrigin = parseValidTargetOrigin(kvOrigin || env?.DEFAULT_TARGET_ORIGIN || "");

    if (!validOrigin) {
      return new Response("Redirect target is not configured.", {
        status: 503,
        headers: buildHeaders({
          "content-type": "text/plain; charset=utf-8",
        }),
      });
    }

    const safePath = normalizeSafePath(incoming.pathname);
    if (safePath === null) {
      return new Response("Bad Request", {
        status: 400,
        headers: buildHeaders({
          "content-type": "text/plain; charset=utf-8",
        }),
      });
    }

    let destination;
    try {
      destination = new URL(`${safePath}${incoming.search}`, validOrigin);
    } catch {
      return new Response("Bad Request", {
        status: 400,
        headers: buildHeaders({
          "content-type": "text/plain; charset=utf-8",
        }),
      });
    }

    if (destination.origin !== validOrigin || destination.protocol !== "https:") {
      return new Response("Bad Request", {
        status: 400,
        headers: buildHeaders({
          "content-type": "text/plain; charset=utf-8",
        }),
      });
    }

    return new Response(null, {
      status: 302,
      headers: buildHeaders({
        location: destination.toString(),
      }),
    });
  },
};
