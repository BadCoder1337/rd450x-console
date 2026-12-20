// rd450x-console toolbar extension for noVNC — ESM entry point.
//
// Loaded into an otherwise-pristine noVNC page via
// <script type="module" src="rd450x/js/main.js"> (injected by webui.go before
// </body>). It builds three control-bar entries that follow noVNC's own UI
// conventions:
//
//   Power:         full chassis control (On / ACPI / Off / Reset / Cycle).
//   Virtual Media: pick local images / WebUSB devices and mount them on the host;
//                  cd/fd/hd can be mounted in parallel, each served on demand
//                  (File.slice / WebUSB — never uploaded in full).
//   Keyboard:      toggle physical-key (scancode) pass-through for international
//                  layouts — patches noVNC's key path locally, no server traffic.
//
// It also adds arrow keys and F1..F12 to noVNC's own Extra keys drawer.
//
// Power and Virtual Media ride the out-of-band /control WebSocket, never the RFB
// video socket, so a control command can't stall the framebuffer.

import _, { l10n } from "../../app/localization.js";
import { installOutsideClose } from "./panel.js";
import { connect } from "./control-socket.js";
import * as power from "./power.js";
import * as vmedia from "./vmedia.js";
import * as keyboard from "./keyboard.js";
import * as extrakeys from "./extrakeys.js";

async function init() {
  const bar = document.getElementById("noVNC_control_bar");
  if (!bar) return; // not the console page

  // noVNC's UI.start() loads the translation dictionary asynchronously; wait for
  // it (a no-op for English) so the toolbar renders localized on first paint
  // instead of flashing English and never re-translating.
  if (l10n.language !== "en") {
    try {
      await l10n.setup([l10n.language], "app/locale/");
    } catch {
      /* fall back to English labels */
    }
  }

  // The control-bar buttons live inside an inner scroll container, not the bar
  // itself. Insert ours next to the settings button, in that same parent.
  const before = document.getElementById("noVNC_settings_button");
  const container = before?.parentNode ?? bar.querySelector(".noVNC_scroll") ?? bar;

  power.build(container, before);
  vmedia.build(container, before);
  keyboard.build(container, before);
  extrakeys.build();

  installOutsideClose();
  connect();
}

// Module scripts defer by default, but guard the readyState anyway in case the DOM
// isn't ready (e.g. if the script is ever loaded differently).
if (document.readyState === "loading")
  document.addEventListener("DOMContentLoaded", init);
else init();
