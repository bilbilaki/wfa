import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

// -- GLOBALS --
late Webview targetWebview; // The main browser window
Webview? inspectorWebview;  // The second window showing the element
Timer? _hoverPollTimer;
int _lastTs = 0;

Future<void> main(List<String> args) async {
  if (runWebViewTitleBarWidget(args)) {
    return;
  }
  WidgetsFlutterBinding.ensureInitialized();
  
  // Create the main "Target" webview object (but don't launch yet)
  targetWebview = await WebviewWindow.create(
    configuration: CreateConfiguration(
      windowHeight: 440,
      windowWidth: 640,
      title: "Target Website",
      titleBarTopPadding: Platform.isMacOS ? 20 : 0,
      userDataFolderWindows: await _getWebViewPath(),
    ),
  );

  runApp(const MaterialApp(home: ControlPanel()));
}

class ControlPanel extends StatefulWidget {
  const ControlPanel({super.key});

  @override
  State<ControlPanel> createState() => _ControlPanelState();
}

class _ControlPanelState extends State<ControlPanel> {
  final TextEditingController _urlController = TextEditingController(
    text: 'https://flutter.dev',
  );
  bool _isLaunched = false;

  @override
  void dispose() {
    _urlController.dispose();
    _hoverPollTimer?.cancel();
    super.dispose();
  }

  void _launchTarget() async {
    if (_isLaunched) return;
    
    setState(() { _isLaunched = true; });

    // 1. Setup the Script Injection
    // This ensures the JS runs immediately on every page load/navigation
    targetWebview.addScriptToExecuteOnDocumentCreated(hoverPickScript);

    // 2. Launch the Window
    targetWebview.launch(_urlController.text);

    // 3. Start the "Bridge" loop
    // Since desktop_webview_window runs in a separate process, we poll for the variable.
    _startBridgeLoop();
  }

  void _openInspector() async {
    // Create the second window
    final w = await WebviewWindow.create(
      configuration: CreateConfiguration(
        windowHeight: 1000,
        windowWidth: 400,
        title: "Element Inspector",
        titleBarTopPadding: Platform.isMacOS ? 20 : 0,
        userDataFolderWindows: await _getWebViewPath(),
      ),
    );
    
    inspectorWebview = w;
    
    // Load the local HTML for the Inspector
    w.launch(makeInspectorDataUrl());
  }

  void _startBridgeLoop() {
    _hoverPollTimer?.cancel();
    _hoverPollTimer = Timer.periodic(const Duration(milliseconds: 60), (_) async {
      try {
        // A. Extract data from Target Window
        final ret = await targetWebview.evaluateJavaScript(
          'JSON.stringify(window.__hoverPickPayload || null)',
        );

        if (ret == null) return;
        final payload = _decodePayload(ret);
        if (payload == null) return;
        
        // Check timestamp to avoid re-rendering same data
        final tsRaw = payload['ts'];
        final ts = tsRaw is num ? tsRaw.toInt() : 0;
        if (ts == 0 || ts == _lastTs) return;
        _lastTs = ts;

        // B. Send data to Inspector Window
        await _updateInspectorWindow(payload);
        
      } catch (e) {
        // Ignore errors (window might be closed or navigating)
      }
    });
  }

  Map<String, dynamic>? _decodePayload(dynamic ret) {
    dynamic value = ret;

    if (value is String) {
      final raw = value.trim();
      if (raw.isEmpty || raw == 'null') return null;

      // Some webview runtimes return a JSON string wrapped as a string value.
      dynamic decoded;
      try {
        decoded = jsonDecode(raw);
      } catch (_) {
        decoded = raw;
      }

      if (decoded is String) {
        final inner = decoded.trim();
        if (inner.isEmpty || inner == 'null') return null;
        try {
          decoded = jsonDecode(inner);
        } catch (_) {
          return null;
        }
      }

      value = decoded;
    }

    if (value is Map) {
      return Map<String, dynamic>.from(value);
    }
    return null;
  }

  Future<void> _updateInspectorWindow(Map<String, dynamic> payload) async {
    final iw = inspectorWebview;
    if (iw == null) return;

    final jsonStr = jsonEncode(payload);
    // Call the JS function defined in `inspectorHtml`
    await iw.evaluateJavaScript("if(window.renderElement) window.renderElement($jsonStr);");
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("Controller")),
      body: Padding(
        padding: const EdgeInsets.all(24.0),
        child: Column(
          children: [
            TextField(
              controller: _urlController,
              decoration: const InputDecoration(
                labelText: "Target URL",
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.open_in_new),
                    label: const Text("1. Launch Target Website"),
                    style: ElevatedButton.styleFrom(padding: const EdgeInsets.all(20)),
                    onPressed: _isLaunched ? null : _launchTarget,
                  ),
                ),
                const SizedBox(width: 20),
                Expanded(
                  child: ElevatedButton.icon(
                    icon: const Icon(Icons.preview),
                    label: const Text("2. Open Inspector Window"),
                    style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.all(20),
                      backgroundColor: Colors.indigo,
                      foregroundColor: Colors.white,
                    ),
                    onPressed: _openInspector,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            const Text(
              "Instructions:\n1. Click 'Launch Target'.\n2. Click 'Open Inspector'.\n3. Hover over elements in the Target window to see them re-rendered in the Inspector.",
              style: TextStyle(color: Colors.grey),
            ),
            const SizedBox(height: 20),
             TextButton(
                  onPressed: () async {
                    await WebviewWindow.clearAll(
                      userDataFolderWindows: await _getWebViewPath(),
                    );
                    debugPrint('clear complete');
                  },
                  child: const Text('Clear all Webview Cache'),
                ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------
// 1. THE INJECTED SCRIPT (Runs in Target Window)
// ---------------------------------------------------------
const String hoverPickScript = r"""
(function () {
  if (window.__hoverPickInstalled__) return;
  window.__hoverPickInstalled__ = true;

  // Helper to calculate CSS selector
  function cssPath(el) {
    if (!el || el.nodeType !== 1) return "";
    const parts = [];
    while (el && el.nodeType === 1 && parts.length < 8) {
      let part = el.tagName.toLowerCase();
      if (el.id) { part += "#" + el.id; parts.unshift(part); break; }
      const cls = (el.className || "").toString().trim().split(/\s+/).filter(Boolean).slice(0, 2);
      if (cls.length) part += "." + cls.join(".");
      parts.unshift(part);
      el = el.parentElement;
    }
    return parts.join(" > ");
  }

  function cleanText(value, maxLen) {
    const s = (value || "").toString().replace(/\s+/g, " ").trim();
    if (!maxLen || s.length <= maxLen) return s;
    return s.slice(0, maxLen) + "...";
  }

  function briefNode(el) {
    if (!el || el.nodeType !== 1) return null;
    return {
      tag: (el.tagName || "").toLowerCase(),
      id: el.id || "",
      class: (el.className || "").toString(),
      path: cssPath(el),
    };
  }

  function collectChildren(el, limit) {
    const out = [];
    if (!el || !el.children) return out;
    const max = Math.min(el.children.length, limit || 10);
    for (let i = 0; i < max; i += 1) {
      const child = briefNode(el.children[i]);
      if (child) out.push(child);
    }
    return out;
  }

  function collectAttrs(el) {
    const out = {};
    if (!el || typeof el.getAttributeNames !== "function") return out;
    const names = el.getAttributeNames().slice(0, 30);
    for (const name of names) {
      out[name] = cleanText(el.getAttribute(name), 300);
    }
    return out;
  }

  // Create Visual Overlay
  const overlay = document.createElement("div");
  Object.assign(overlay.style, {
    position: "fixed", top: "0", left: "0",
    width: "0", height: "0",
    outline: "3px solid #ff0055",
    background: "rgba(255, 0, 85, 0.1)",
    zIndex: "2147483647",
    pointerEvents: "none",
    transition: "all 0.1s ease"
  });
  document.documentElement.appendChild(overlay);

  window.__hoverPickPayload = null;
  let raf = 0;
  let lastKey = "";

  window.addEventListener("mousemove", function (e) {
    if (raf) return;
    raf = requestAnimationFrame(() => {
      raf = 0;
      const el = document.elementFromPoint(e.clientX, e.clientY);
      if (!el || el === overlay) return;

      const r = el.getBoundingClientRect();
      
      // Update Overlay Position
      overlay.style.top = r.top + "px";
      overlay.style.left = r.left + "px";
      overlay.style.width = r.width + "px";
      overlay.style.height = r.height + "px";

      // Optimization: Only update global var if element changed
      const key = (el.tagName||"") + r.left + r.top;
      if (key === lastKey) return;
      lastKey = key;

      const style = window.getComputedStyle(el);
      const attrs = collectAttrs(el);
      const isScriptTag = (el.tagName || "").toLowerCase() === "script";
      const hasInlineScript = Object.keys(attrs).some((name) => name.toLowerCase().startsWith("on"));

      let defaultValue = "";
      let value = "";
      let checked = null;
      let selectedIndex = null;
      try {
        if ("defaultValue" in el) defaultValue = cleanText(el.defaultValue, 400);
        if ("value" in el) value = cleanText(el.value, 400);
        if ("checked" in el) checked = !!el.checked;
        if ("selectedIndex" in el) selectedIndex = Number(el.selectedIndex);
      } catch (_) {}

      const href = cleanText(el.getAttribute("href") || el.href || "", 600);
      const src = cleanText(el.getAttribute("src") || el.src || "", 600);
      const outerHTML = (el.outerHTML || "").toString();
      const maxOuter = 20000;
      const outerTrimmed = outerHTML.length > maxOuter ? outerHTML.slice(0, maxOuter) + "\n<!-- truncated -->" : outerHTML;

      // EXPORT DATA TO FLUTTER
      window.__hoverPickPayload = {
        tag: el.tagName.toLowerCase(),
        id: el.id || "",
        class: (el.className || "").toString(),
        text: cleanText(el.innerText || el.textContent || "", 400),
        path: cssPath(el),
        parent: briefNode(el.parentElement),
        children: collectChildren(el, 12),
        childCount: el.children ? el.children.length : 0,
        attrs: attrs,
        name: cleanText(el.getAttribute("name"), 200),
        type: cleanText(el.getAttribute("type"), 80),
        href: href,
        src: src,
        value: value,
        defaultValue: defaultValue,
        placeholder: cleanText(el.getAttribute("placeholder"), 200),
        hasContent: !!cleanText(el.innerText || el.textContent || value, 1),
        isScriptTag: isScriptTag,
        hasInlineScript: hasInlineScript,
        containsScriptDescendant: !!el.querySelector("script"),
        outerHTML: outerTrimmed,
        outerHTMLTruncated: outerHTML.length > maxOuter,
        rect: { width: r.width, height: r.height },
        styles: {
            color: style.color,
            background: style.backgroundColor,
            fontSize: style.fontSize,
            fontWeight: style.fontWeight,
            display: style.display,
        },
        checked: checked,
        selectedIndex: selectedIndex,
        ts: Date.now()
      };
    });
  }, { passive: true });
})();
""";

// ---------------------------------------------------------
// 2. THE INSPECTOR HTML (Runs in Inspector Window)
// ---------------------------------------------------------
String makeInspectorDataUrl() {
  const html = """
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8"/>
<style>
  * { box-sizing: border-box; }
  body { background: #1e1e1e; color: #eee; font-family: sans-serif; padding: 16px; overflow: auto; margin: 0; }
  h3 { color: #888; border-bottom: 1px solid #333; padding-bottom: 10px; margin-top: 0; }
  .tabs { display: flex; gap: 8px; margin: 0 0 12px; }
  .tab-btn {
    border: 1px solid #3a3a3a;
    background: #282828;
    color: #ddd;
    padding: 8px 10px;
    border-radius: 6px;
    cursor: pointer;
    font-size: 12px;
  }
  .tab-btn.active { background: #1664c0; border-color: #2f77cf; color: #fff; }
  .tab-panel { display: none; }
  .tab-panel.active { display: block; }
  #preview-container {
    padding: 20px;
    border: 1px dashed #555;
    border-radius: 8px;
    background: #252525;
    min-height: 100px;
    display: flex;
    align-items: center;
    justify-content: center;
    margin-bottom: 20px;
  }

  /* The 'Ghost' element that mimics the real one */
  #ghost-element {
    padding: 10px;
    border: 1px solid transparent;
    max-width: 100%;
  }

  .prop-grid { display: grid; grid-template-columns: 80px 1fr; gap: 8px; font-size: 13px; }
  .label { color: #888; text-align: right; padding-right: 10px; }
  .val { color: #4fc3f7; font-family: monospace; white-space: pre-wrap; word-break: break-all; }
  .actions { display: flex; gap: 8px; align-items: center; margin: 8px 0 16px; flex-wrap: wrap; }
  .btn {
    border: 1px solid #3f3f3f;
    background: #303030;
    color: #e6e6e6;
    border-radius: 6px;
    padding: 7px 10px;
    cursor: pointer;
    font-size: 12px;
  }
  .btn:hover { background: #3a3a3a; }
  #copy-status { color: #8bc34a; font-size: 12px; }
  #source-code {
    background: #111;
    border: 1px solid #333;
    border-radius: 8px;
    padding: 12px;
    font-family: monospace;
    font-size: 12px;
    color: #b4d9ff;
    white-space: pre-wrap;
    word-break: break-word;
    max-height: 300px;
    overflow: auto;
  }
</style>
</head>
<body>

  <div class="tabs">
    <button class="tab-btn active" data-tab="tab-details">Details</button>
    <button class="tab-btn" data-tab="tab-source">Source</button>
  </div>

  <div class="actions">
    <button class="btn" id="btn-copy-outer">Copy OuterHTML</button>
    <button class="btn" id="btn-copy-meta">Copy Metadata JSON</button>
    <span id="copy-status"></span>
  </div>

  <div id="tab-details" class="tab-panel active">
    <h3>Live Mirror</h3>
    <div id="preview-container">
      <div id="ghost-element">Hover something...</div>
    </div>

    <h3>Details</h3>
    <div class="prop-grid">
      <div class="label">Tag</div><div class="val" id="d-tag">-</div>
      <div class="label">ID</div><div class="val" id="d-id">-</div>
      <div class="label">Classes</div><div class="val" id="d-class">-</div>
      <div class="label">Size</div><div class="val" id="d-size">-</div>
      <div class="label">Path</div><div class="val" id="d-path">-</div>
      <div class="label">Parent</div><div class="val" id="d-parent">-</div>
      <div class="label">Children</div><div class="val" id="d-children">-</div>
      <div class="label">Href</div><div class="val" id="d-href">-</div>
      <div class="label">Src</div><div class="val" id="d-src">-</div>
      <div class="label">Name</div><div class="val" id="d-name">-</div>
      <div class="label">Type</div><div class="val" id="d-type">-</div>
      <div class="label">Value</div><div class="val" id="d-value">-</div>
      <div class="label">Default</div><div class="val" id="d-default-value">-</div>
      <div class="label">Checked</div><div class="val" id="d-checked">-</div>
      <div class="label">Selected</div><div class="val" id="d-selected-index">-</div>
      <div class="label">Placeholder</div><div class="val" id="d-placeholder">-</div>
      <div class="label">Has Content</div><div class="val" id="d-has-content">-</div>
      <div class="label">Script Info</div><div class="val" id="d-script-info">-</div>
      <div class="label">Attrs</div><div class="val" id="d-attrs">-</div>
    </div>
  </div>

  <div id="tab-source" class="tab-panel">
    <h3>Source Code</h3>
    <pre id="source-code">Hover an element to inspect its outerHTML.</pre>
  </div>

  <script>
    let lastData = null;

    function norm(value) {
      if (value === undefined || value === null || value === "") return "—";
      return String(value);
    }

    function nodeLabel(node) {
      if (!node) return "—";
      const tag = node.tag || "";
      const id = node.id ? "#" + node.id : "";
      const path = node.path ? " :: " + node.path : "";
      return tag + id + path;
    }

    function setVal(id, value) {
      const el = document.getElementById(id);
      if (el) el.textContent = norm(value);
    }

    function showStatus(text, ok) {
      const status = document.getElementById("copy-status");
      status.textContent = text || "";
      status.style.color = ok ? "#8bc34a" : "#ef5350";
      if (text) {
        window.setTimeout(() => { status.textContent = ""; }, 1500);
      }
    }

    async function copyText(text) {
      if (!text) return false;
      if (navigator.clipboard && window.isSecureContext) {
        try {
          await navigator.clipboard.writeText(text);
          return true;
        } catch (_) {}
      }
      try {
        const ta = document.createElement("textarea");
        ta.value = text;
        ta.style.position = "fixed";
        ta.style.left = "-9999px";
        document.body.appendChild(ta);
        ta.select();
        const ok = document.execCommand("copy");
        document.body.removeChild(ta);
        return !!ok;
      } catch (_) {
        return false;
      }
    }

    function activateTab(tabId) {
      document.querySelectorAll(".tab-btn").forEach((btn) => {
        btn.classList.toggle("active", btn.getAttribute("data-tab") === tabId);
      });
      document.querySelectorAll(".tab-panel").forEach((panel) => {
        panel.classList.toggle("active", panel.id === tabId);
      });
    }

    document.querySelectorAll(".tab-btn").forEach((btn) => {
      btn.addEventListener("click", () => activateTab(btn.getAttribute("data-tab")));
    });

    document.getElementById("btn-copy-outer").addEventListener("click", async () => {
      const ok = await copyText(lastData && lastData.outerHTML ? lastData.outerHTML : "");
      showStatus(ok ? "OuterHTML copied" : "Copy failed", ok);
    });

    document.getElementById("btn-copy-meta").addEventListener("click", async () => {
      const raw = lastData ? JSON.stringify(lastData, null, 2) : "";
      const ok = await copyText(raw);
      showStatus(ok ? "Metadata copied" : "Copy failed", ok);
    });

    window.renderElement = function(data) {
      if(!data) return;
      lastData = data;

      // 1. Update Text Details
      setVal('d-tag', data.tag);
      setVal('d-id', data.id);
      setVal('d-class', data['class']);
      setVal('d-size', Math.round(data.rect.width) + " x " + Math.round(data.rect.height));
      setVal('d-path', data.path);
      setVal('d-parent', nodeLabel(data.parent));
      const children = Array.isArray(data.children) ? data.children : [];
      setVal(
        'd-children',
        children.length
          ? children.map((child, i) => (i + 1) + ". " + nodeLabel(child)).join("\\n")
          : "—"
      );
      setVal('d-href', data.href);
      setVal('d-src', data.src);
      setVal('d-name', data.name);
      setVal('d-type', data.type);
      setVal('d-value', data.value);
      setVal('d-default-value', data.defaultValue);
      setVal('d-checked', data.checked === null ? "—" : String(data.checked));
      setVal('d-selected-index', data.selectedIndex === null ? "—" : String(data.selectedIndex));
      setVal('d-placeholder', data.placeholder);
      setVal('d-has-content', String(!!data.hasContent));
      setVal(
        'd-script-info',
        "isScriptTag=" + String(!!data.isScriptTag) +
        ", hasInlineScript=" + String(!!data.hasInlineScript) +
        ", containsScriptDescendant=" + String(!!data.containsScriptDescendant)
      );
      setVal('d-attrs', data.attrs ? JSON.stringify(data.attrs, null, 2) : "—");
      document.getElementById("source-code").textContent = data.outerHTML || "—";

      // 2. Re-render Visual Element
      const ghost = document.getElementById('ghost-element');
      
      // Reset styles
      ghost.style.cssText = "";
      ghost.className = "";
      
      // Apply extracted content
      ghost.textContent = data.text || "<" + data.tag + ">";
      
      // Apply extracted styles to make it look "Real"
      if(data.styles) {
          ghost.style.color = data.styles.color;
          ghost.style.backgroundColor = data.styles.background;
          ghost.style.fontSize = data.styles.fontSize;
          ghost.style.fontWeight = data.styles.fontWeight;
          
          // Force it to be visible block for preview
          ghost.style.display = "block";
          ghost.style.border = "1px solid #444";
      }
    };
  </script>
</body>
</html>
""";

  return Uri.dataFromString(html, mimeType: 'text/html', encoding: utf8).toString();
}

Future<String> _getWebViewPath() async {
  final document = await getApplicationDocumentsDirectory();
  return p.join(document.path, 'desktop_webview_window');
}
