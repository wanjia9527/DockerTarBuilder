#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/image_utils.sh
source "${SCRIPT_DIR}/image_utils.sh"

GH_REPOSITORY="$(trim_str "${GH_REPOSITORY-${GITHUB_REPOSITORY-}}")"
RELEASES_JSON_FILE="$(trim_str "${RELEASES_JSON_FILE-}")"
PACKAGES_JSON_FILE="$(trim_str "${PACKAGES_JSON_FILE-}")"
WATCHLIST_FILE="$(trim_str "${WATCHLIST_FILE-watchlist.yml}")"
GH_PROXY_PREFIX="$(trim_str "${GH_PROXY_PREFIX-}")"
GH_PROXY_PREFIX="${GH_PROXY_PREFIX%/}"
CATALOG_OUT_DIR="$(trim_str "${CATALOG_OUT_DIR-./public}")"
GH_BIN="${GH_BIN:-gh}"

mkdir -p "$CATALOG_OUT_DIR"

# Load releases JSON.
releases_json="[]"
if [[ -n "$RELEASES_JSON_FILE" ]]; then
  if [[ ! -f "$RELEASES_JSON_FILE" ]]; then
    printf 'Error: RELEASES_JSON_FILE not found: %s\n' "$RELEASES_JSON_FILE" >&2
    exit 1
  fi
  releases_json="$(cat "$RELEASES_JSON_FILE")"
elif [[ -n "$GH_REPOSITORY" ]] && command -v "$GH_BIN" >/dev/null 2>&1; then
  releases_json="$("$GH_BIN" api "repos/${GH_REPOSITORY}/releases?per_page=30" 2>/dev/null || printf '[]')"
fi

# Validate releases JSON is an array.
if ! printf '%s' "$releases_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
  releases_json="[]"
fi

# Load GHCR packages JSON (gracefully empty if unavailable).
packages_json="[]"
if [[ -n "$PACKAGES_JSON_FILE" ]]; then
  if [[ ! -f "$PACKAGES_JSON_FILE" ]]; then
    printf 'Error: PACKAGES_JSON_FILE not found: %s\n' "$PACKAGES_JSON_FILE" >&2
    exit 1
  fi
  packages_json="$(cat "$PACKAGES_JSON_FILE")"
elif [[ -n "$GH_REPOSITORY" && "$GH_REPOSITORY" == *"/"* ]] && command -v "$GH_BIN" >/dev/null 2>&1; then
  owner="${GH_REPOSITORY%%/*}"
  if pkgs_try="$("$GH_BIN" api "users/${owner}/packages?package_type=container&per_page=100" 2>/dev/null)" && printf '%s' "$pkgs_try" | jq -e 'type == "array"' >/dev/null 2>&1; then
    packages_json="$pkgs_try"
  elif pkgs_try="$("$GH_BIN" api "orgs/${owner}/packages?package_type=container&per_page=100" 2>/dev/null)" && printf '%s' "$pkgs_try" | jq -e 'type == "array"' >/dev/null 2>&1; then
    packages_json="$pkgs_try"
  fi
fi

if ! printf '%s' "$packages_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
  packages_json="[]"
fi

# Load watchlist entries JSON (gracefully empty if missing).
watchlist_entries="[]"
if [[ -f "$WATCHLIST_FILE" ]] && command -v yq >/dev/null 2>&1; then
  yq_ver="$(yq --version 2>&1 || true)"
  if printf '%s' "$yq_ver" | grep -qi 'mikefarah'; then
    wl_raw="$(yq eval -o=json '.' "$WATCHLIST_FILE" 2>/dev/null || printf '{}')"
  else
    wl_raw="$(yq '.' "$WATCHLIST_FILE" 2>/dev/null || printf '{}')"
  fi
  if printf '%s' "$wl_raw" | jq -e 'type == "object"' >/dev/null 2>&1; then
    watchlist_entries="$(printf '%s' "$wl_raw" | jq '[.images[]? | {source: (.source // ""), target_name: (.target_name // ""), platform: (.platform // "all"), tag_pattern: (.tag_pattern // ""), enabled: (if .enabled == false then false else true end)}]')"
  fi
fi

generated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
catalog_json_path="${CATALOG_OUT_DIR}/catalog.json"
index_html_path="${CATALOG_OUT_DIR}/index.html"

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
printf '%s' "$releases_json" > "${tmp_dir}/releases.json"
printf '%s' "$packages_json" > "${tmp_dir}/packages.json"
printf '%s' "$watchlist_entries" > "${tmp_dir}/watchlist.json"

python3 - "$tmp_dir" "$catalog_json_path" "$index_html_path" "$GH_REPOSITORY" "$GH_PROXY_PREFIX" "$generated_at" <<'PY'
import html
import json
import os
import re
import sys

tmp_dir, catalog_json_path, index_html_path, repo, proxy_prefix, generated_at = sys.argv[1:7]

def human_size(num):
    try:
        b = int(num or 0)
    except (ValueError, TypeError):
        return "0 B"
    if b >= 1073741824:
        return f"{b / 1073741824:.2f} GiB"
    if b >= 1048576:
        return f"{b / 1048576:.2f} MiB"
    if b >= 1024:
        return f"{b / 1024:.2f} KiB"
    return f"{b} B"

def infer_arch(tag_name, asset_name):
    combined = f"{tag_name} {asset_name}".lower()
    if "amd64" in combined and "arm64" in combined:
        return "multi"
    if "multi" in combined:
        return "multi"
    if "arm64" in combined:
        return "arm64"
    if "arm32" in combined or "armv7" in combined:
        return "arm32"
    if "armv6" in combined:
        return "armv6"
    if "amd64" in combined:
        return "amd64"
    if "386" in combined:
        return "386"
    if "riscv64" in combined:
        return "riscv64"
    return "unknown"

with open(os.path.join(tmp_dir, "releases.json"), encoding="utf-8") as f:
    raw_releases = json.load(f)
with open(os.path.join(tmp_dir, "packages.json"), encoding="utf-8") as f:
    raw_packages = json.load(f)
with open(os.path.join(tmp_dir, "watchlist.json"), encoding="utf-8") as f:
    watchlist = json.load(f)

owner = repo.split("/")[0].lower() if "/" in repo else ""

releases = []
for rel in raw_releases:
    tag_name = str(rel.get("tag_name") or "")
    rel_name = str(rel.get("name") or tag_name)
    html_url = str(rel.get("html_url") or "")
    published_at = str(rel.get("published_at") or rel.get("created_at") or "")
    assets = []
    for a in rel.get("assets") or []:
        name = str(a.get("name") or "")
        size = int(a.get("size") or 0)
        dl_url = str(a.get("browser_download_url") or "")
        updated_at = str(a.get("updated_at") or a.get("created_at") or "")
        arch = infer_arch(tag_name, name)
        if name.endswith(".tar.zst"):
            load_cmd = f"zstd -dc {name} | docker load"
        elif ".part" in name:
            base_part = re.sub(r"\.part[0-9]+$", "", name)
            load_cmd = f"cat {base_part}.part* | docker load"
        elif name.endswith(".sh"):
            load_cmd = f"bash {name}"
        elif name == "SHA256SUMS.txt":
            load_cmd = "sha256sum -c SHA256SUMS.txt"
        else:
            load_cmd = f"docker load -i {name}"
        assets.append({
            "name": name,
            "size": size,
            "size_human": human_size(size),
            "updated_at": updated_at,
            "download_url": dl_url,
            "arch": arch,
            "load_command": load_cmd,
        })
    releases.append({
        "tag_name": tag_name,
        "name": rel_name,
        "html_url": html_url,
        "published_at": published_at,
        "assets": assets,
    })

packages = []
for pkg in raw_packages:
    name = str(pkg.get("name") or "")
    if not name:
        continue
    pkg_owner = str((pkg.get("owner") or {}).get("login") or owner).lower()
    image_ref = f"ghcr.io/{pkg_owner}/{name}:latest" if pkg_owner else f"ghcr.io/{name}:latest"
    packages.append({
        "name": name,
        "owner": pkg_owner,
        "visibility": str(pkg.get("visibility") or "public"),
        "updated_at": str(pkg.get("updated_at") or pkg.get("created_at") or ""),
        "html_url": str(pkg.get("html_url") or ""),
        "pull_command": f"docker pull {image_ref}",
        "image_ref": image_ref,
    })

catalog = {
    "generated_at": generated_at,
    "repository": repo,
    "gh_proxy_prefix": proxy_prefix,
    "packages": packages,
    "releases": releases,
    "watchlist": watchlist,
}

with open(catalog_json_path, "w", encoding="utf-8") as f:
    json.dump(catalog, f, indent=2, ensure_ascii=False)
    f.write("\n")

# Safe JSON embedding for <script type="application/json"> (prevents </script> breakout / XSS).
embedded_json = json.dumps(catalog, ensure_ascii=False).replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")
esc_repo = html.escape(repo or "DockerTarBuilder")
esc_gen = html.escape(generated_at)
esc_proxy = html.escape(proxy_prefix)

html_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>{esc_repo} — Image &amp; Release Catalog</title>
  <style>
    :root {{
      --bg: #f6f8fa;
      --surface: #ffffff;
      --border: #d0d7de;
      --text: #1f2328;
      --muted: #656d76;
      --accent: #0969da;
      --accent-soft: #ddf4ff;
      --code-bg: #f0f3f6;
      --ok: #1a7f37;
    }}
    @media (prefers-color-scheme: dark) {{
      :root {{
        --bg: #0d1117;
        --surface: #161b22;
        --border: #30363d;
        --text: #e6edf3;
        --muted: #8b949e;
        --accent: #58a6ff;
        --accent-soft: #1f334a;
        --code-bg: #0d1117;
        --ok: #3fb950;
      }}
    }}
    [data-theme="light"] {{
      --bg: #f6f8fa;
      --surface: #ffffff;
      --border: #d0d7de;
      --text: #1f2328;
      --muted: #656d76;
      --accent: #0969da;
      --accent-soft: #ddf4ff;
      --code-bg: #f0f3f6;
      --ok: #1a7f37;
    }}
    [data-theme="dark"] {{
      --bg: #0d1117;
      --surface: #161b22;
      --border: #30363d;
      --text: #e6edf3;
      --muted: #8b949e;
      --accent: #58a6ff;
      --accent-soft: #1f334a;
      --code-bg: #0d1117;
      --ok: #3fb950;
    }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
      background: var(--bg);
      color: var(--text);
      line-height: 1.5;
    }}
    .container {{ max-width: 1120px; margin: 0 auto; padding: 24px 16px 48px; }}
    header {{
      display: flex;
      flex-wrap: wrap;
      justify-content: space-between;
      align-items: center;
      gap: 12px;
      padding-bottom: 16px;
      border-bottom: 1px solid var(--border);
      margin-bottom: 20px;
    }}
    h1 {{ margin: 0; font-size: 1.5rem; }}
    .meta {{ color: var(--muted); font-size: 0.875rem; }}
    .controls {{
      display: flex;
      flex-wrap: wrap;
      gap: 10px;
      align-items: center;
      margin-bottom: 20px;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 12px;
    }}
    input[type="search"], input[type="url"] {{
      flex: 1 1 240px;
      padding: 8px 12px;
      border: 1px solid var(--border);
      border-radius: 6px;
      background: var(--bg);
      color: var(--text);
      font-size: 0.9rem;
    }}
    .btn {{
      border: 1px solid var(--border);
      background: var(--surface);
      color: var(--text);
      padding: 6px 12px;
      border-radius: 6px;
      cursor: pointer;
      font-size: 0.85rem;
      white-space: nowrap;
    }}
    .btn:hover {{ border-color: var(--accent); color: var(--accent); }}
    .btn.active {{ background: var(--accent-soft); border-color: var(--accent); color: var(--accent); font-weight: 600; }}
    .pills {{ display: flex; flex-wrap: wrap; gap: 6px; }}
    .proxy-row {{
      display: flex;
      flex-wrap: wrap;
      align-items: center;
      gap: 8px;
      width: 100%;
      padding-top: 8px;
      border-top: 1px solid var(--border);
      font-size: 0.85rem;
      color: var(--muted);
    }}
    h2 {{ margin: 28px 0 12px; font-size: 1.15rem; }}
    .grid {{
      display: grid;
      grid-template-columns: repeat(auto-fill, minmax(320px, 1fr));
      gap: 12px;
    }}
    .card {{
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 10px;
      padding: 14px;
      display: flex;
      flex-direction: column;
      gap: 8px;
    }}
    .card-title {{ font-weight: 600; word-break: break-word; }}
    .badge {{
      display: inline-block;
      padding: 2px 8px;
      border-radius: 999px;
      font-size: 0.75rem;
      background: var(--accent-soft);
      color: var(--accent);
      margin-right: 6px;
    }}
    .cmd-box {{
      display: flex;
      align-items: center;
      gap: 6px;
      background: var(--code-bg);
      border: 1px solid var(--border);
      border-radius: 6px;
      padding: 6px 8px;
    }}
    .cmd-box code {{
      flex: 1;
      overflow-x: auto;
      font-size: 0.8rem;
      white-space: nowrap;
      font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
    }}
    .empty {{
      color: var(--muted);
      font-style: italic;
      padding: 12px;
      background: var(--surface);
      border: 1px dashed var(--border);
      border-radius: 8px;
    }}
    table {{
      width: 100%;
      border-collapse: collapse;
      background: var(--surface);
      border: 1px solid var(--border);
      border-radius: 10px;
      overflow: hidden;
    }}
    th, td {{
      text-align: left;
      padding: 10px 12px;
      border-bottom: 1px solid var(--border);
      font-size: 0.875rem;
      vertical-align: top;
    }}
    th {{ background: var(--code-bg); font-weight: 600; }}
    .table-wrap {{ overflow-x: auto; }}
  </style>
</head>
<body>
  <div class="container">
    <header>
      <div>
        <h1>{esc_repo} — Catalog</h1>
        <div class="meta">Generated at {esc_gen} · Offline Tar Archives &amp; GHCR Mirror Index</div>
      </div>
      <button id="themeToggle" class="btn" type="button">Toggle Theme</button>
    </header>

    <div class="controls">
      <input id="searchInput" type="search" placeholder="Search images, tags, or archive filenames..." aria-label="Search catalog">
      <div id="archPills" class="pills"></div>
      <div class="proxy-row">
        <label><input id="proxyToggle" type="checkbox" {"checked" if proxy_prefix else ""}> Use GH_PROXY_PREFIX</label>
        <input id="proxyInput" type="url" value="{esc_proxy}" placeholder="https://mirror.example.com" aria-label="GitHub proxy prefix">
      </div>
    </div>

    <section>
      <h2>Synced GHCR Images</h2>
      <div id="packagesContainer" class="grid"></div>
    </section>

    <section>
      <h2>Release Offline Tar Archives</h2>
      <div id="releasesContainer"></div>
    </section>

    <section>
      <h2>Watchlist Entries</h2>
      <div id="watchlistContainer" class="table-wrap"></div>
    </section>
  </div>

  <script id="catalog-data" type="application/json">{embedded_json}</script>
  <script>
    (function () {{
      const data = JSON.parse(document.getElementById("catalog-data").textContent || "{{}}");
      const searchInput = document.getElementById("searchInput");
      const archPills = document.getElementById("archPills");
      const proxyToggle = document.getElementById("proxyToggle");
      const proxyInput = document.getElementById("proxyInput");
      const packagesContainer = document.getElementById("packagesContainer");
      const releasesContainer = document.getElementById("releasesContainer");
      const watchlistContainer = document.getElementById("watchlistContainer");
      const themeToggle = document.getElementById("themeToggle");

      let selectedArch = "all";

      function makeEl(tag, cls, text) {{
        const el = document.createElement(tag);
        if (cls) el.className = cls;
        if (text !== undefined && text !== null) el.textContent = String(text);
        return el;
      }}

      function copyCmd(text, btn) {{
        if (navigator.clipboard && navigator.clipboard.writeText) {{
          navigator.clipboard.writeText(text).then(() => {{
            const orig = btn.textContent;
            btn.textContent = "Copied";
            setTimeout(() => {{ btn.textContent = orig; }}, 1200);
          }}).catch(() => {{}});
        }}
      }}

      function makeCmdBox(cmdText) {{
        const box = makeEl("div", "cmd-box");
        const code = makeEl("code", "", cmdText);
        const btn = makeEl("button", "btn", "Copy");
        btn.type = "button";
        btn.addEventListener("click", () => copyCmd(cmdText, btn));
        box.appendChild(code);
        box.appendChild(btn);
        return box;
      }}

      function effectiveUrl(url) {{
        const prefix = (proxyInput.value || "").trim().replace(/\\/+$/, "");
        if (proxyToggle.checked && prefix && url.startsWith("https://github.com/")) {{
          return prefix + "/" + url;
        }}
        return url;
      }}

      const arches = new Set(["all"]);
      (data.releases || []).forEach(r => {{
        (r.assets || []).forEach(a => {{
          if (a.arch) arches.add(a.arch);
        }});
      }});
      Array.from(arches).forEach(arch => {{
        const btn = makeEl("button", "btn" + (arch === selectedArch ? " active" : ""), arch.toUpperCase());
        btn.type = "button";
        btn.addEventListener("click", () => {{
          selectedArch = arch;
          Array.from(archPills.children).forEach(c => c.classList.remove("active"));
          btn.classList.add("active");
          render();
        }});
        archPills.appendChild(btn);
      }});

      themeToggle.addEventListener("click", () => {{
        const cur = document.documentElement.getAttribute("data-theme");
        const next = cur === "dark" ? "light" : "dark";
        document.documentElement.setAttribute("data-theme", next);
      }});

      searchInput.addEventListener("input", render);
      proxyToggle.addEventListener("change", render);
      proxyInput.addEventListener("input", render);

      function render() {{
        const q = (searchInput.value || "").trim().toLowerCase();

        // Render GHCR packages
        packagesContainer.innerHTML = "";
        const pkgs = (data.packages || []).filter(p => {{
          if (!q) return true;
          return (p.name + " " + p.image_ref + " " + p.pull_command).toLowerCase().includes(q);
        }});
        if (pkgs.length === 0) {{
          packagesContainer.appendChild(makeEl("div", "empty", "No matching GHCR packages."));
        }} else {{
          pkgs.forEach(p => {{
            const card = makeEl("div", "card");
            card.appendChild(makeEl("div", "card-title", p.name));
            const meta = makeEl("div", "meta");
            meta.appendChild(makeEl("span", "badge", p.visibility || "public"));
            meta.appendChild(document.createTextNode(p.updated_at || ""));
            card.appendChild(meta);
            card.appendChild(makeCmdBox(p.pull_command || ("docker pull " + p.image_ref)));
            packagesContainer.appendChild(card);
          }});
        }}

        // Render Releases
        releasesContainer.innerHTML = "";
        let anyAssets = false;
        (data.releases || []).forEach(rel => {{
          const assets = (rel.assets || []).filter(a => {{
            const matchArch = selectedArch === "all" || a.arch === selectedArch;
            const matchQuery = !q || (rel.tag_name + " " + rel.name + " " + a.name + " " + a.arch).toLowerCase().includes(q);
            return matchArch && matchQuery;
          }});
          if (assets.length === 0) return;
          anyAssets = true;
          const wrap = makeEl("div", "card");
          wrap.style.marginBottom = "12px";
          const header = makeEl("div", "card-title", (rel.name || rel.tag_name) + " (" + rel.tag_name + ")");
          wrap.appendChild(header);
          const tblWrap = makeEl("div", "table-wrap");
          const tbl = makeEl("table");
          const thead = document.createElement("thead");
          const hr = document.createElement("tr");
          ["Archive", "Arch", "Size", "Updated", "Commands"].forEach(h => hr.appendChild(makeEl("th", "", h)));
          thead.appendChild(hr);
          tbl.appendChild(thead);
          const tbody = document.createElement("tbody");
          assets.forEach(a => {{
            const tr = document.createElement("tr");
            tr.appendChild(makeEl("td", "", a.name));
            tr.appendChild(makeEl("td", "", a.arch));
            tr.appendChild(makeEl("td", "", a.size_human));
            tr.appendChild(makeEl("td", "", a.updated_at));
            const cmdTd = document.createElement("td");
            const dlUrl = effectiveUrl(a.download_url || "");
            if (dlUrl) {{
              cmdTd.appendChild(makeCmdBox("curl -fLO " + dlUrl));
            }}
            if (a.load_command) {{
              const spacer = makeEl("div");
              spacer.style.height = "6px";
              cmdTd.appendChild(spacer);
              cmdTd.appendChild(makeCmdBox(a.load_command));
            }}
            tr.appendChild(cmdTd);
            tbody.appendChild(tr);
          }});
          tbl.appendChild(tbody);
          tblWrap.appendChild(tbl);
          wrap.appendChild(tblWrap);
          releasesContainer.appendChild(wrap);
        }});
        if (!anyAssets) {{
          releasesContainer.appendChild(makeEl("div", "empty", "No matching release assets."));
        }}

        // Render Watchlist
        watchlistContainer.innerHTML = "";
        const wl = (data.watchlist || []).filter(w => {{
          if (!q) return true;
          return (w.source + " " + w.target_name + " " + w.platform + " " + w.tag_pattern).toLowerCase().includes(q);
        }});
        if (wl.length === 0) {{
          watchlistContainer.appendChild(makeEl("div", "empty", "No watchlist entries configured."));
        }} else {{
          const tbl = makeEl("table");
          const thead = document.createElement("thead");
          const hr = document.createElement("tr");
          ["Source", "Target Name", "Platform", "Tag Pattern", "Enabled"].forEach(h => hr.appendChild(makeEl("th", "", h)));
          thead.appendChild(hr);
          tbl.appendChild(thead);
          const tbody = document.createElement("tbody");
          wl.forEach(w => {{
            const tr = document.createElement("tr");
            tr.appendChild(makeEl("td", "", w.source || "-"));
            tr.appendChild(makeEl("td", "", w.target_name || "(auto)"));
            tr.appendChild(makeEl("td", "", w.platform || "all"));
            tr.appendChild(makeEl("td", "", w.tag_pattern || "-"));
            tr.appendChild(makeEl("td", "", w.enabled ? "yes" : "no"));
            tbody.appendChild(tr);
          }});
          tbl.appendChild(tbody);
          watchlistContainer.appendChild(tbl);
        }}
      }}

      render();
    }})();
  </script>
</body>
</html>
"""

with open(index_html_path, "w", encoding="utf-8") as f:
    f.write(html_doc)
PY

printf 'Catalog JSON written to %s\n' "$catalog_json_path"
printf 'Catalog HTML written to %s\n' "$index_html_path"
