# SPDX-License-Identifier: BSD-2-Clause-Patent
"""macOS-style HTML/CSS/JS frontend for Lenovo Legion Y700 Gen 4 (TB322FC / elden) wizard.

Designed around native macOS Setup Assistant / System Settings UX:
  - Step 1: 4 vertically stacked floating action cards with crisp icons, self-evident copy,
    staggered spring entrance, hover elevation, and one-click direct advance (zero extra Continue click)
  - Route-aware dynamic stepper: 3-step express flow for On-Device Installer / OTA Update /
    Android Restore; 4-step flow for PC Custom Multi-OS Assembly
  - Live "Next Action Coach" banner that inspects missing inputs & live 9008 USB state and tells
    the user in one plain sentence exactly what to do next
  - Authentic Apple Light/Dark palette, translucent NSVisualEffectView sidebar, native <dialog>
    sheets with overscroll-behavior: contain, and prefers-reduced-motion support
"""
from __future__ import annotations

import json


def render_gui_html(*, session_token: str, release_tag: str) -> str:
    """Render the self-contained macOS-style animated guided wizard page."""
    token_json = json.dumps(session_token)
    tag_json = json.dumps(release_tag)
    return f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light dark">
  <title>Y700 四代安装向导</title>
  <link rel="icon" href="data:,">
  <style>
    :root {{
      /* MANDATORY: Match macOS Light / Dark appearance natively */
      color-scheme: light dark;

      /* Apple macOS System Palette — Light */
      --win-bg-l: #f5f5f7;
      --sidebar-bg-l: rgba(235, 235, 240, 0.84);
      --sidebar-native-l: rgba(242, 242, 246, 0.56);
      --card-bg-l: #ffffff;
      --field-bg-l: #ffffff;
      --subtle-bg-l: rgba(0, 0, 0, 0.038);
      --hover-bg-l: rgba(0, 0, 0, 0.055);
      --sep-l: rgba(0, 0, 0, 0.09);
      --divider-l: rgba(0, 0, 0, 0.065);
      --text-l: #1d1d1f;
      --text-2-l: #6e6e73;
      --text-3-l: #86868b;

      --blue-l: #007aff;
      --blue-hover-l: #0071e3;
      --blue-bg-l: rgba(0, 122, 255, 0.10);
      --green-l: #1b873f;
      --green-dot-l: #34c759;
      --green-bg-l: rgba(52, 199, 89, 0.13);
      --orange-l: #c25e00;
      --orange-dot-l: #ff9500;
      --orange-bg-l: rgba(255, 149, 0, 0.13);
      --red-l: #d70015;
      --red-dot-l: #ff3b30;
      --red-bg-l: rgba(255, 59, 48, 0.12);
      --purple-l: #af52de;

      /* Apple macOS System Palette — Dark */
      --win-bg-d: #1e1e1e;
      --sidebar-bg-d: rgba(38, 38, 40, 0.88);
      --sidebar-native-d: rgba(34, 34, 37, 0.52);
      --card-bg-d: #2a2a2c;
      --field-bg-d: #232325;
      --subtle-bg-d: rgba(255, 255, 255, 0.06);
      --hover-bg-d: rgba(255, 255, 255, 0.095);
      --sep-d: rgba(255, 255, 255, 0.11);
      --divider-d: rgba(255, 255, 255, 0.08);
      --text-d: #f5f5f7;
      --text-2-d: #98989d;
      --text-3-d: #6e6e73;

      --blue-d: #0a84ff;
      --blue-hover-d: #3397ff;
      --blue-bg-d: rgba(10, 132, 255, 0.16);
      --green-d: #30d158;
      --green-dot-d: #30d158;
      --green-bg-d: rgba(48, 209, 88, 0.16);
      --orange-d: #ff9f0a;
      --orange-dot-d: #ff9f0a;
      --orange-bg-d: rgba(255, 159, 10, 0.16);
      --red-d: #ff453a;
      --red-dot-d: #ff453a;
      --red-bg-d: rgba(255, 69, 58, 0.16);
      --purple-d: #bf5af2;

      /* Active tokens */
      --win-bg: var(--win-bg-l);
      --sidebar-bg: var(--sidebar-bg-l);
      --sidebar-native: var(--sidebar-native-l);
      --card-bg: var(--card-bg-l);
      --field-bg: var(--field-bg-l);
      --subtle-bg: var(--subtle-bg-l);
      --hover-bg: var(--hover-bg-l);
      --sep: var(--sep-l);
      --divider: var(--divider-l);
      --text: var(--text-l);
      --text-2: var(--text-2-l);
      --text-3: var(--text-3-l);
      --blue: var(--blue-l);
      --blue-hover: var(--blue-hover-l);
      --blue-bg: var(--blue-bg-l);
      --green: var(--green-l);
      --green-dot: var(--green-dot-l);
      --green-bg: var(--green-bg-l);
      --orange: var(--orange-l);
      --orange-dot: var(--orange-dot-l);
      --orange-bg: var(--orange-bg-l);
      --red: var(--red-l);
      --red-dot: var(--red-dot-l);
      --red-bg: var(--red-bg-l);
      --purple: var(--purple-l);

      --shadow-card: 0 1px 3px rgba(0, 0, 0, 0.05), 0 4px 12px rgba(0, 0, 0, 0.03);
      --shadow-card-hover: 0 6px 20px rgba(0, 0, 0, 0.09), 0 1px 3px rgba(0, 0, 0, 0.06);
      --shadow-btn: 0 0.5px 1px rgba(0, 0, 0, 0.12);
      --radius-card: 12px;
      --radius-ctrl: 7px;

      accent-color: var(--blue);
    }}

    @media (prefers-color-scheme: dark) {{
      :root {{
        --win-bg: var(--win-bg-d);
        --sidebar-bg: var(--sidebar-bg-d);
        --sidebar-native: var(--sidebar-native-d);
        --card-bg: var(--card-bg-d);
        --field-bg: var(--field-bg-d);
        --subtle-bg: var(--subtle-bg-d);
        --hover-bg: var(--hover-bg-d);
        --sep: var(--sep-d);
        --divider: var(--divider-d);
        --text: var(--text-d);
        --text-2: var(--text-2-d);
        --text-3: var(--text-3-d);
        --blue: var(--blue-d);
        --blue-hover: var(--blue-hover-d);
        --blue-bg: var(--blue-bg-d);
        --green: var(--green-d);
        --green-dot: var(--green-dot-d);
        --green-bg: var(--green-bg-d);
        --orange: var(--orange-d);
        --orange-dot: var(--orange-dot-d);
        --orange-bg: var(--orange-bg-d);
        --red: var(--red-d);
        --red-dot: var(--red-dot-d);
        --red-bg: var(--red-bg-d);
        --purple: var(--purple-d);
        --shadow-card: inset 0 0.5px 0 rgba(255, 255, 255, 0.07), 0 2px 8px rgba(0, 0, 0, 0.22);
        --shadow-card-hover: inset 0 0.5px 0 rgba(255, 255, 255, 0.12), 0 10px 26px rgba(0, 0, 0, 0.36);
        --shadow-btn: 0 0.5px 1px rgba(0, 0, 0, 0.45);
      }}
    }}

    @supports (color: light-dark(white, black)) {{
      :root {{
        --win-bg: light-dark(var(--win-bg-l), var(--win-bg-d));
        --sidebar-bg: light-dark(var(--sidebar-bg-l), var(--sidebar-bg-d));
        --sidebar-native: light-dark(var(--sidebar-native-l), var(--sidebar-native-d));
        --card-bg: light-dark(var(--card-bg-l), var(--card-bg-d));
        --field-bg: light-dark(var(--field-bg-l), var(--field-bg-d));
        --subtle-bg: light-dark(var(--subtle-bg-l), var(--subtle-bg-d));
        --hover-bg: light-dark(var(--hover-bg-l), var(--hover-bg-d));
        --sep: light-dark(var(--sep-l), var(--sep-d));
        --divider: light-dark(var(--divider-l), var(--divider-d));
        --text: light-dark(var(--text-l), var(--text-d));
        --text-2: light-dark(var(--text-2-l), var(--text-2-d));
        --text-3: light-dark(var(--text-3-l), var(--text-3-d));
        --blue: light-dark(var(--blue-l), var(--blue-d));
        --blue-hover: light-dark(var(--blue-hover-l), var(--blue-hover-d));
        --blue-bg: light-dark(var(--blue-bg-l), var(--blue-bg-d));
        --green: light-dark(var(--green-l), var(--green-d));
        --green-dot: light-dark(var(--green-dot-l), var(--green-dot-d));
        --green-bg: light-dark(var(--green-bg-l), var(--green-bg-d));
        --orange: light-dark(var(--orange-l), var(--orange-d));
        --orange-dot: light-dark(var(--orange-dot-l), var(--orange-dot-d));
        --orange-bg: light-dark(var(--orange-bg-l), var(--orange-bg-d));
        --red: light-dark(var(--red-l), var(--red-d));
        --red-dot: light-dark(var(--red-dot-l), var(--red-dot-d));
        --red-bg: light-dark(var(--red-bg-l), var(--red-bg-d));
        --purple: light-dark(var(--purple-l), var(--purple-d));
      }}
    }}

    * {{ box-sizing: border-box; }}

    html, body {{
      margin: 0;
      height: 100%;
      overflow: hidden;
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display", "PingFang SC", "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
      font-size: 13.5px;
      line-height: 1.48;
      color: var(--text);
      background: var(--win-bg);
      -webkit-font-smoothing: antialiased;
      accent-color: var(--blue);
      user-select: none;
    }}

    input, textarea, pre, code, .selectable {{ user-select: text; }}
    body.native-mac {{ background: transparent; }}

    /* Compositor-friendly macOS Spring Keyframes */
    @keyframes cardPopIn {{
      from {{ opacity: 0; transform: translateY(14px) scale(0.985); }}
      to   {{ opacity: 1; transform: translateY(0) scale(1); }}
    }}

    @keyframes slideInRight {{
      from {{ opacity: 0; transform: translateX(22px); }}
      to   {{ opacity: 1; transform: translateX(0); }}
    }}

    @keyframes slideInLeft {{
      from {{ opacity: 0; transform: translateX(-22px); }}
      to   {{ opacity: 1; transform: translateX(0); }}
    }}

    @keyframes pulseDot {{
      0%, 100% {{ transform: scale(1); opacity: 1; }}
      50% {{ transform: scale(1.25); opacity: 0.72; }}
    }}

    @keyframes ctaGlow {{
      0% {{ box-shadow: 0 0 0 0 color-mix(in srgb, var(--blue) 45%, transparent); }}
      70% {{ box-shadow: 0 0 0 7px color-mix(in srgb, var(--blue) 0%, transparent); }}
      100% {{ box-shadow: 0 0 0 0 color-mix(in srgb, var(--blue) 0%, transparent); }}
    }}

    @media (prefers-reduced-motion: reduce) {{
      *, *::before, *::after {{
        animation-duration: 0.01ms !important;
        transition-duration: 0.01ms !important;
      }}
    }}

    /* macOS Split-View Window Layout */
    .window {{
      display: grid;
      grid-template-columns: 242px 1fr;
      height: 100vh;
      width: 100vw;
    }}

    @media (max-width: 780px) {{
      html, body {{ overflow: auto; }}
      .window {{ grid-template-columns: 1fr; height: auto; min-height: 100vh; }}
    }}

    /* Left Translucent Sidebar */
    .sidebar {{
      display: flex;
      flex-direction: column;
      background: var(--sidebar-bg);
      border-right: 1px solid var(--sep);
      padding: 16px 12px 14px;
      backdrop-filter: blur(24px) saturate(180%);
      -webkit-backdrop-filter: blur(24px) saturate(180%);
      overflow-y: auto;
    }}

    body.native-mac .sidebar {{
      background: var(--sidebar-native);
      padding-top: 42px;
    }}

    .sidebar-brand {{
      display: flex;
      align-items: center;
      gap: 10px;
      padding: 4px 8px 14px;
      margin-bottom: 6px;
      border-bottom: 1px solid var(--divider);
    }}

    .app-icon {{
      width: 36px;
      height: 36px;
      border-radius: 9px;
      background: linear-gradient(150deg, #32a8ff 0%, #007aff 52%, #5856d6 100%);
      color: #fff;
      display: grid;
      place-items: center;
      font-weight: 700;
      font-size: 14px;
      letter-spacing: -0.02em;
      box-shadow: 0 2px 8px rgba(0, 122, 255, 0.30), inset 0 0.5px 0 rgba(255, 255, 255, 0.45);
      flex-shrink: 0;
    }}

    .sidebar-brand h1 {{
      margin: 0;
      font-size: 14px;
      font-weight: 600;
      letter-spacing: -0.01em;
      line-height: 1.25;
    }}

    .sidebar-brand .ver {{
      font-size: 11px;
      color: var(--text-2);
      margin-top: 1px;
    }}

    .nav-head {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 8px 8px 6px;
    }}

    .nav-label {{
      font-size: 11px;
      font-weight: 600;
      color: var(--text-3);
    }}

    .nav-frac {{
      font-size: 11px;
      font-weight: 600;
      color: var(--blue);
      font-variant-numeric: tabular-nums;
    }}

    .rail-bar {{
      height: 4px;
      margin: 0 8px 14px;
      border-radius: 999px;
      background: var(--divider);
      overflow: hidden;
    }}

    .rail-bar-fill {{
      height: 100%;
      width: 0%;
      border-radius: 999px;
      background: var(--blue);
      transition: width 0.34s cubic-bezier(0.22, 1, 0.36, 1);
    }}

    /* Strictly read-only macOS Installer vertical progress timeline (non-clickable) */
    .progress-timeline {{
      list-style: none;
      margin: 0;
      padding: 2px 8px 0;
      display: flex;
      flex-direction: column;
      gap: 0;
      pointer-events: none;
    }}

    .step-node {{
      position: relative;
      display: flex;
      align-items: flex-start;
      gap: 11px;
      padding-bottom: 18px;
      transition: opacity 0.2s ease;
    }}

    .step-node:last-child {{
      padding-bottom: 4px;
    }}

    /* Vertical connector line between step circles */
    .step-node:not(:last-child)::before {{
      content: "";
      position: absolute;
      left: 10px;
      top: 23px;
      bottom: 2px;
      width: 2px;
      border-radius: 2px;
      background: var(--divider);
      transition: background 0.28s ease;
    }}

    .step-node.done:not(:last-child)::before {{
      background: var(--green-dot);
    }}

    .step-node.pending {{
      opacity: 0.52;
    }}

    .step-num {{
      position: relative;
      z-index: 1;
      width: 22px;
      height: 22px;
      border-radius: 50%;
      display: grid;
      place-items: center;
      font-size: 11px;
      font-weight: 700;
      background: var(--subtle-bg);
      border: 1.5px solid var(--sep);
      color: var(--text-2);
      flex-shrink: 0;
      transition: background 0.22s ease, border-color 0.22s ease, color 0.22s ease, box-shadow 0.22s ease;
    }}

    .step-node.active .step-num {{
      background: var(--blue);
      border-color: var(--blue);
      color: #ffffff;
      box-shadow: 0 0 0 4px color-mix(in srgb, var(--blue) 18%, transparent);
    }}

    .step-node.done .step-num {{
      background: var(--green-dot);
      border-color: var(--green-dot);
      color: #ffffff;
    }}

    .step-text {{
      padding-top: 1px;
      min-width: 0;
    }}

    .step-title {{
      font-size: 13px;
      font-weight: 500;
      line-height: 1.25;
      color: var(--text);
    }}

    .step-node.active .step-title {{
      font-weight: 650;
      color: var(--blue);
    }}

    .step-sub {{
      font-size: 11px;
      color: var(--text-2);
      margin-top: 2px;
      line-height: 1.3;
    }}

    .sidebar-spacer {{ flex: 1; }}

    .status-group {{
      background: var(--subtle-bg);
      border: 1px solid var(--divider);
      border-radius: 9px;
      padding: 8px 10px;
      display: flex;
      flex-direction: column;
      gap: 7px;
      margin-bottom: 10px;
    }}

    .status-row {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 8px;
      font-size: 11.5px;
    }}

    .status-row .lbl {{ color: var(--text-2); }}

    .status-pill {{
      display: inline-flex;
      align-items: center;
      gap: 5px;
      font-weight: 600;
      font-size: 11.5px;
    }}

    .status-pill.ok {{ color: var(--green); }}
    .status-pill.warn {{ color: var(--orange); }}

    .dot {{
      width: 7px;
      height: 7px;
      border-radius: 50%;
      background: currentColor;
      display: inline-block;
      flex-shrink: 0;
    }}

    .status-pill.ok .dot {{ animation: pulseDot 2.4s ease-in-out infinite; }}

    .sidebar-tools {{
      display: grid;
      grid-template-columns: 1fr 1fr;
      gap: 6px;
    }}

    .sidebar-btn {{
      padding: 6px 8px;
      border-radius: 7px;
      border: 1px solid var(--sep);
      background: var(--card-bg);
      color: var(--text);
      font: inherit;
      font-size: 11.5px;
      font-weight: 500;
      cursor: pointer;
      text-align: center;
      box-shadow: var(--shadow-btn);
      transition: background 0.12s ease;
    }}

    .sidebar-btn:hover {{ background: var(--hover-bg); }}

    /* Right Main Content Pane */
    .main-pane {{
      display: flex;
      flex-direction: column;
      min-width: 0;
      height: 100vh;
      background: var(--win-bg);
    }}

    @media (max-width: 780px) {{ .main-pane {{ height: auto; }} }}

    .titlebar {{
      height: 44px;
      flex-shrink: 0;
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 0 24px;
      border-bottom: 1px solid var(--divider);
      background: var(--win-bg);
    }}

    .titlebar-left {{
      display: flex;
      align-items: center;
      gap: 10px;
      min-width: 0;
    }}

    .back-pill {{
      display: inline-flex;
      align-items: center;
      gap: 4px;
      height: 25px;
      padding: 0 9px 0 6px;
      border-radius: 6px;
      border: 1px solid var(--sep);
      background: var(--card-bg);
      color: var(--text);
      font: inherit;
      font-size: 12px;
      font-weight: 500;
      cursor: pointer;
      box-shadow: var(--shadow-btn);
      transition: background 0.12s ease;
    }}

    .back-pill:hover:not(:disabled) {{ background: var(--hover-bg); }}
    .back-pill:disabled {{ opacity: 0.45; cursor: not-allowed; }}

    .titlebar-title {{
      font-size: 13.5px;
      font-weight: 600;
      color: var(--text);
      letter-spacing: -0.01em;
    }}

    .titlebar-meta {{ font-size: 11.5px; color: var(--text-2); }}

    .scroll-body {{
      flex: 1;
      overflow-y: auto;
      padding: 22px 28px 28px;
    }}

    .content-inner {{
      max-width: 720px;
      margin: 0 auto;
    }}

    .step-stage.anim-forward {{
      animation: slideInRight 0.28s cubic-bezier(0.22, 1, 0.36, 1) both;
    }}

    .step-stage.anim-back {{
      animation: slideInLeft 0.28s cubic-bezier(0.22, 1, 0.36, 1) both;
    }}

    .panel-head {{ margin-bottom: 18px; }}

    .panel-head h2 {{
      margin: 0 0 4px;
      font-size: 22px;
      font-weight: 700;
      letter-spacing: -0.025em;
    }}

    .panel-head p {{
      margin: 0;
      font-size: 13.5px;
      color: var(--text-2);
    }}

    .hidden {{ display: none !important; }}

    /* STEP 1: Four Vertically Stacked Floating Action Pop-Cards */
    .action-stack {{
      display: flex;
      flex-direction: column;
      gap: 12px;
    }}

    .action-card {{
      position: relative;
      display: grid;
      grid-template-columns: 52px 1fr 24px;
      align-items: center;
      gap: 16px;
      width: 100%;
      padding: 16px 18px;
      border-radius: 14px;
      border: 1px solid var(--sep);
      background: var(--card-bg);
      color: var(--text);
      text-align: left;
      cursor: pointer;
      font: inherit;
      box-shadow: var(--shadow-card);
      transition: transform 0.20s cubic-bezier(0.22, 1, 0.36, 1),
                  box-shadow 0.20s ease,
                  border-color 0.16s ease,
                  background 0.16s ease;
      animation: cardPopIn 0.38s cubic-bezier(0.22, 1, 0.36, 1) both;
    }}

    .action-card:nth-child(1) {{ animation-delay: 0.02s; }}
    .action-card:nth-child(2) {{ animation-delay: 0.08s; }}
    .action-card:nth-child(3) {{ animation-delay: 0.14s; }}
    .action-card:nth-child(4) {{ animation-delay: 0.20s; }}

    .action-card:hover {{
      transform: translateY(-2px) scale(1.006);
      border-color: color-mix(in srgb, var(--blue) 62%, var(--sep));
      box-shadow: var(--shadow-card-hover);
    }}

    .action-card:active {{
      transform: translateY(0) scale(0.992);
    }}

    .action-card.featured {{
      border-color: color-mix(in srgb, var(--blue) 38%, var(--sep));
      background: linear-gradient(135deg, color-mix(in srgb, var(--blue) 4.5%, var(--card-bg)) 0%, var(--card-bg) 65%);
    }}

    .action-icon {{
      width: 52px;
      height: 52px;
      border-radius: 13px;
      display: grid;
      place-items: center;
      color: #ffffff;
      flex-shrink: 0;
      box-shadow: 0 4px 12px rgba(0, 0, 0, 0.14), inset 0 0.5px 0 rgba(255, 255, 255, 0.42);
      transition: transform 0.22s cubic-bezier(0.22, 1, 0.36, 1);
    }}

    .action-card:hover .action-icon {{
      transform: scale(1.06);
    }}

    .ic-blue   {{ background: linear-gradient(145deg, #32a8ff 0%, #007aff 100%); }}
    .ic-indigo {{ background: linear-gradient(145deg, #7d7aff 0%, #5856d6 100%); }}
    .ic-green  {{ background: linear-gradient(145deg, #34d369 0%, #1db954 100%); }}
    .ic-orange {{ background: linear-gradient(145deg, #ffb340 0%, #ff8c00 100%); }}

    .action-body {{ min-width: 0; }}

    .action-title-row {{
      display: flex;
      align-items: center;
      flex-wrap: wrap;
      gap: 8px;
      margin-bottom: 3px;
    }}

    .action-title-row h3 {{
      margin: 0;
      font-size: 15.5px;
      font-weight: 650;
      letter-spacing: -0.015em;
    }}

    .action-desc {{
      margin: 0 0 8px;
      font-size: 13px;
      color: var(--text-2);
    }}

    .tag-row {{
      display: flex;
      flex-wrap: wrap;
      gap: 6px;
    }}

    .mini-tag {{
      font-size: 11px;
      font-weight: 500;
      padding: 2px 8px;
      border-radius: 999px;
      background: var(--subtle-bg);
      color: var(--text-2);
    }}

    .action-chevron {{
      width: 24px;
      height: 24px;
      display: grid;
      place-items: center;
      color: var(--text-3);
      transition: transform 0.20s cubic-bezier(0.22, 1, 0.36, 1), color 0.16s ease;
    }}

    .action-card:hover .action-chevron {{
      transform: translateX(4px);
      color: var(--blue);
    }}

    .badge {{
      font-size: 11px;
      font-weight: 600;
      padding: 2px 8px;
      border-radius: 999px;
      background: var(--green-bg);
      color: var(--green);
    }}

    .badge.info {{ background: var(--blue-bg); color: var(--blue); }}
    .badge.warn {{ background: var(--orange-bg); color: var(--orange); }}

    /* Live Coach Banner (Strong Guidance on Steps 2/3/4) */
    .coach-bar {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 12px 15px;
      border-radius: 11px;
      border: 1px solid color-mix(in srgb, var(--blue) 28%, var(--sep));
      background: var(--blue-bg);
      margin-bottom: 14px;
      font-size: 13px;
      transition: background 0.18s ease, border-color 0.18s ease;
    }}

    .coach-bar.ready {{
      border-color: color-mix(in srgb, var(--green-dot) 38%, var(--sep));
      background: var(--green-bg);
    }}

    .coach-bar .coach-main {{
      display: flex;
      align-items: center;
      gap: 10px;
      min-width: 0;
    }}

    .coach-dot {{
      width: 22px;
      height: 22px;
      border-radius: 50%;
      display: grid;
      place-items: center;
      font-size: 12px;
      font-weight: 700;
      background: var(--blue);
      color: #fff;
      flex-shrink: 0;
    }}

    .coach-bar.ready .coach-dot {{ background: var(--green-dot); }}

    /* Grouped Cards */
    .card {{
      background: var(--card-bg);
      border: 1px solid var(--sep);
      border-radius: var(--radius-card);
      padding: 15px 16px;
      margin-bottom: 12px;
      box-shadow: var(--shadow-card);
    }}

    .card-head {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 10px;
      margin-bottom: 11px;
    }}

    .card-head h3 {{
      margin: 0;
      font-size: 14px;
      font-weight: 600;
      letter-spacing: -0.01em;
    }}

    .grid-3 {{
      display: grid;
      grid-template-columns: repeat(3, minmax(0, 1fr));
      gap: 10px;
    }}

    @media (max-width: 660px) {{ .grid-3 {{ grid-template-columns: 1fr; }} }}

    .choice-card {{
      display: flex;
      flex-direction: column;
      gap: 5px;
      padding: 13px 14px;
      border-radius: 11px;
      border: 1.5px solid var(--sep);
      background: var(--card-bg);
      color: var(--text);
      text-align: left;
      cursor: pointer;
      font: inherit;
      box-shadow: var(--shadow-card);
      transition: border-color 0.14s ease, box-shadow 0.14s ease, transform 0.14s ease;
    }}

    .choice-card:hover {{
      transform: translateY(-1px);
      border-color: color-mix(in srgb, var(--blue) 55%, var(--sep));
    }}

    .choice-card.selected {{
      border-color: var(--blue);
      box-shadow: 0 0 0 3px color-mix(in srgb, var(--blue) 18%, transparent);
    }}

    .choice-card h3 {{ margin: 2px 0 0; font-size: 14px; font-weight: 600; }}
    .choice-card p {{ margin: 0; font-size: 12px; color: var(--text-2); }}

    .callout {{
      border-radius: 10px;
      padding: 11px 14px;
      border: 1px solid var(--sep);
      background: var(--subtle-bg);
      font-size: 12.5px;
      margin-bottom: 12px;
    }}

    .callout.ok {{ background: var(--green-bg); border-color: color-mix(in srgb, var(--green-dot) 30%, transparent); }}
    .callout.warn {{ background: var(--orange-bg); border-color: color-mix(in srgb, var(--orange-dot) 32%, transparent); }}
    .callout.danger {{ background: var(--red-bg); border-color: color-mix(in srgb, var(--red-dot) 32%, transparent); }}

    /* Form Controls */
    .field {{ margin-bottom: 11px; }}
    .field:last-child {{ margin-bottom: 0; }}
    .field label {{ display: block; font-size: 12.5px; font-weight: 500; margin-bottom: 4px; }}
    .hint {{ font-size: 11.5px; color: var(--text-2); margin-top: 3px; }}
    #firehose-status.callout {{ margin: 6px 0; overflow-wrap: anywhere; }}
    .input-row {{ display: flex; gap: 8px; align-items: center; }}

    input[type="text"], input[type="password"], select {{
      width: 100%;
      height: 31px;
      padding: 0 10px;
      border-radius: var(--radius-ctrl);
      border: 1px solid var(--sep);
      background: var(--field-bg);
      color: var(--text);
      font: inherit;
      font-size: 13px;
    }}

    input[type="text"]:focus, input[type="password"]:focus, select:focus {{
      outline: none;
      border-color: var(--blue);
      box-shadow: 0 0 0 3px color-mix(in srgb, var(--blue) 22%, transparent);
    }}

    .check-label {{
      display: flex;
      align-items: flex-start;
      gap: 8px;
      font-size: 13px;
      cursor: pointer;
      margin: 7px 0;
    }}

    .check-label input[type="checkbox"] {{
      margin-top: 2px;
      width: 15px;
      height: 15px;
      flex-shrink: 0;
      accent-color: var(--blue);
    }}

    /* macOS Push Buttons */
    .btn {{
      display: inline-flex;
      align-items: center;
      justify-content: center;
      gap: 5px;
      height: 30px;
      padding: 0 13px;
      border-radius: var(--radius-ctrl);
      border: 1px solid var(--sep);
      background: var(--card-bg);
      color: var(--text);
      font: inherit;
      font-size: 13px;
      font-weight: 500;
      cursor: pointer;
      white-space: nowrap;
      box-shadow: var(--shadow-btn);
      transition: background 0.12s ease, opacity 0.12s ease, transform 0.10s ease;
    }}

    .btn:hover:not(:disabled) {{ background: var(--hover-bg); }}
    .btn:active:not(:disabled) {{ transform: scale(0.98); }}
    .btn:disabled {{ opacity: 0.45; cursor: not-allowed; }}

    .btn.primary {{
      border-color: transparent;
      background: linear-gradient(180deg, color-mix(in srgb, var(--blue) 88%, #ffffff) 0%, var(--blue) 100%);
      color: #ffffff;
      box-shadow: 0 1px 2px rgba(0, 122, 255, 0.28), inset 0 0.5px 0 rgba(255, 255, 255, 0.22);
    }}

    .btn.primary:hover:not(:disabled) {{ background: var(--blue-hover); }}
    .btn.primary.ready-pulse {{ animation: ctaGlow 0.9s ease-out 1; }}
    .btn.danger {{ border-color: transparent; background: var(--red-dot); color: #ffffff; }}
    .btn.sm {{ height: 26px; padding: 0 10px; font-size: 12px; }}

    /* macOS Segmented Control */
    .segmented {{
      display: inline-flex;
      padding: 2px;
      border-radius: 8px;
      background: var(--subtle-bg);
      border: 1px solid var(--divider);
      gap: 2px;
      margin-bottom: 10px;
    }}

    .segmented button {{
      border: none;
      background: transparent;
      color: var(--text);
      font: inherit;
      font-size: 12px;
      font-weight: 500;
      padding: 4px 11px;
      border-radius: 6px;
      cursor: pointer;
    }}

    .segmented button.active {{
      background: var(--card-bg);
      box-shadow: 0 1px 2px rgba(0, 0, 0, 0.10);
    }}

    /* Bottom Action Bar */
    .bottom-bar {{
      height: 56px;
      flex-shrink: 0;
      display: flex;
      align-items: center;
      justify-content: space-between;
      padding: 0 28px;
      border-top: 1px solid var(--sep);
      background: var(--win-bg);
    }}

    /* Disk Utility Storage Bar */
    .storage-bar {{
      display: flex;
      height: 24px;
      border-radius: 6px;
      overflow: hidden;
      background: var(--subtle-bg);
      border: 1px solid var(--sep);
      margin: 8px 0 10px;
      gap: 1px;
    }}

    .storage-seg {{
      display: flex;
      align-items: center;
      justify-content: center;
      color: #ffffff;
      font-size: 11px;
      font-weight: 600;
      font-variant-numeric: tabular-nums;
      white-space: nowrap;
      overflow: hidden;
      transition: width 0.16s ease;
    }}

    .seg-android {{ background: #34c759; }}
    .seg-linux {{ background: #af52de; }}
    .seg-shared {{ background: #ff9500; }}
    .seg-macos {{ background: #007aff; }}

    .legend {{
      display: flex;
      flex-wrap: wrap;
      gap: 14px;
      font-size: 12px;
      font-variant-numeric: tabular-nums;
      margin-bottom: 12px;
      color: var(--text-2);
    }}

    .legend b {{ color: var(--text); }}
    .legend-item {{ display: inline-flex; align-items: center; gap: 6px; }}
    .swatch {{ width: 9px; height: 9px; border-radius: 50%; display: inline-block; }}

    .slider-row {{
      display: grid;
      grid-template-columns: 132px 1fr 112px;
      align-items: center;
      gap: 12px;
      margin-bottom: 8px;
      font-variant-numeric: tabular-nums;
    }}

    .slider-row strong {{ text-align: right; font-size: 12.5px; font-weight: 600; }}
    input[type="range"] {{ width: 100%; accent-color: var(--blue); cursor: pointer; }}

    @supports not (accent-color: auto) {{
      input[type="range"] {{ -webkit-appearance: none; appearance: none; background: transparent; }}
      input[type="range"]::-webkit-slider-runnable-track {{ height: 6px; border-radius: 3px; background: var(--sep); }}
      input[type="range"]::-webkit-slider-thumb {{ -webkit-appearance: none; height: 16px; width: 16px; border-radius: 50%; background: var(--blue); margin-top: -5px; }}
    }}

    /* KV & Illustrated 3-Step Strip */
    .kv-grid {{
      display: grid;
      grid-template-columns: repeat(auto-fit, minmax(165px, 1fr));
      gap: 9px;
      margin-bottom: 12px;
    }}

    .kv-card {{
      padding: 9px 12px;
      border-radius: 8px;
      border: 1px solid var(--divider);
      background: var(--subtle-bg);
    }}

    .kv-card .k {{ font-size: 11px; color: var(--text-2); }}
    .kv-card .v {{ font-size: 13px; font-weight: 600; margin-top: 2px; word-break: break-word; }}

    /* Live 9008 Hardware Radar Gate Banner */
    .edl-radar {{
      display: flex;
      align-items: center;
      justify-content: space-between;
      gap: 12px;
      padding: 11px 14px;
      border-radius: 10px;
      border: 1px solid color-mix(in srgb, var(--orange-dot) 38%, var(--sep));
      background: var(--orange-bg);
      margin-bottom: 11px;
      font-size: 12.5px;
      transition: background 0.2s ease, border-color 0.2s ease;
    }}

    .edl-radar.connected {{
      border-color: color-mix(in srgb, var(--green-dot) 45%, var(--sep));
      background: var(--green-bg);
    }}

    .edl-radar-main {{
      display: flex;
      align-items: center;
      gap: 10px;
      min-width: 0;
    }}

    .radar-dot {{
      width: 10px;
      height: 10px;
      border-radius: 50%;
      background: var(--orange-dot);
      flex-shrink: 0;
      animation: pulseDot 1.3s ease-in-out infinite;
    }}

    .edl-radar.connected .radar-dot {{
      background: var(--green-dot);
      animation: none;
    }}

    .edl-steps {{
      display: grid;
      grid-template-columns: repeat(3, 1fr);
      gap: 8px;
      margin-bottom: 12px;
    }}

    @media (max-width: 640px) {{ .edl-steps {{ grid-template-columns: 1fr; }} }}

    .edl-step {{
      padding: 10px 11px;
      border-radius: 9px;
      background: var(--subtle-bg);
      border: 1px solid var(--divider);
      font-size: 12px;
      color: var(--text-2);
    }}

    .edl-step b {{ display: block; margin-bottom: 2px; color: var(--text); }}

    progress {{ width: 100%; height: 8px; accent-color: var(--blue); }}

    pre.logbox {{
      color-scheme: dark;
      accent-color: var(--blue);
      background: #141416;
      color: #e5e5ea;
      border: 1px solid rgba(255, 255, 255, 0.10);
      border-radius: 8px;
      padding: 11px 13px;
      font-family: ui-monospace, "SF Mono", Menlo, Monaco, Consolas, monospace;
      font-size: 11.5px;
      line-height: 1.5;
      max-height: 250px;
      overflow: auto;
      white-space: pre-wrap;
      word-break: break-word;
      margin: 8px 0 0;
    }}

    details summary {{ cursor: pointer; font-size: 12.5px; font-weight: 500; color: var(--blue); }}

    /* Native macOS Sheet Dialogs */
    dialog {{
      border: 1px solid var(--sep);
      border-radius: 14px;
      background: var(--card-bg);
      color: var(--text);
      max-width: min(490px, calc(100vw - 32px));
      width: 100%;
      padding: 20px 22px;
      box-shadow: 0 22px 58px rgba(0, 0, 0, 0.30);
      overscroll-behavior: contain;
    }}

    dialog::backdrop {{
      background: rgba(0, 0, 0, 0.36);
      backdrop-filter: blur(4px);
      overscroll-behavior: contain;
    }}

    dialog h3 {{ margin: 0 0 6px; font-size: 16px; font-weight: 700; letter-spacing: -0.01em; }}
    .dialog-actions {{ display: flex; justify-content: flex-end; gap: 8px; margin-top: 16px; }}
  </style>
</head>
<body>
  <div class="window">
    <!-- Left macOS Translucent Sidebar -->
    <aside class="sidebar">
      <div class="sidebar-brand" data-drag-region>
        <div class="app-icon" aria-hidden="true">Y7</div>
        <div>
          <h1>Y700 四代安装向导</h1>
          <div class="ver" id="sidebar-ver">原生 macOS & 多系统</div>
        </div>
      </div>

      <div class="nav-head">
        <span class="nav-label">安装进度</span>
        <span class="nav-frac" id="nav-frac">1 / 3</span>
      </div>
      <div class="rail-bar" role="progressbar" aria-label="向导进度" aria-valuemin="0" aria-valuemax="100" aria-valuenow="33" id="rail-bar">
        <div class="rail-bar-fill" id="rail-bar-fill"></div>
      </div>
      <ol class="progress-timeline" id="stepper-nav" aria-label="安装步骤进度"></ol>

      <div class="sidebar-spacer"></div>

      <div class="status-group">
        <div class="status-row">
          <span class="lbl">绿锁密钥</span>
          <span id="pill-key" class="status-pill ok"><span class="dot"></span> 公开 AOSP 绿锁密钥已内置</span>
        </div>
        <div class="status-row">
          <span class="lbl">高通 9008</span>
          <span id="pill-edl" class="status-pill warn"><span class="dot"></span> 检测中…</span>
        </div>
      </div>

      <div class="sidebar-tools">
        <button type="button" class="sidebar-btn" id="btn-open-mirror">镜像加速</button>
        <button type="button" class="sidebar-btn" id="btn-open-tools">工具与日志</button>
        <button type="button" class="sidebar-btn" id="btn-sidebar-ai-report" style="grid-column: 1 / -1;">复制 AI 排障诊断包</button>
      </div>
    </aside>

    <!-- Right Main Pane -->
    <div class="main-pane">
      <header class="titlebar" data-drag-region>
        <div class="titlebar-left">
          <button type="button" class="back-pill hidden" id="btn-top-back" aria-label="返回上一步">
            <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M10 3.5L5.5 8 10 12.5"/></svg>
            <span>返回</span>
          </button>
          <span class="titlebar-title" id="toolbar-title">选择要执行的操作</span>
        </div>
        <span class="titlebar-meta" id="host-summary">正在读取本机环境…</span>
      </header>

      <main class="scroll-body">
        <div class="content-inner">
          <!-- PAGE 1: Four Vertically Stacked Direct-Click Floating Cards -->
          <section id="page-home" class="step-stage">
            <div class="panel-head">
              <h2>点一下，直接开始</h2>
              <p>每一步都会告诉你该做什么；首次装机直接点第一项，最快最省心。</p>
            </div>

            <div class="action-stack" id="mode-cards">
              <button type="button" class="action-card featured" data-mode="tablet_installer">
                <div class="action-icon ic-blue" aria-hidden="true">
                  <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
                    <rect x="3" y="4" width="18" height="14" rx="3"></rect>
                    <path d="M12 8v5m-2.5-2.5L12 13l2.5-2.5"></path>
                    <path d="M8 21h8"></path>
                  </svg>
                </div>
                <div class="action-body">
                  <div class="action-title-row">
                    <h3>给新平板装系统</h3>
                    <span class="badge">推荐 · 3 步完成</span>
                  </div>
                  <p class="action-desc">电脑 6 秒送入触控安装器，后面全在平板 3K 屏幕上选单/双/三系统并连 Wi-Fi 装完。</p>
                  <div class="tag-row">
                    <span class="mini-tag">免提固件</span>
                    <span class="mini-tag">内置绿锁密钥</span>
                    <span class="mini-tag">Win / Mac / Linux 通用</span>
                  </div>
                </div>
                <div class="action-chevron" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
                </div>
              </button>

              <button type="button" class="action-card" data-mode="pc_install">
                <div class="action-icon ic-indigo" aria-hidden="true">
                  <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
                    <rect x="3" y="4" width="18" height="12" rx="2.5"></rect>
                    <path d="M2 19h20"></path>
                    <path d="M7 9h4m2 0h4"></path>
                  </svg>
                </div>
                <div class="action-body">
                  <div class="action-title-row">
                    <h3>在电脑上定制空间并离线打包</h3>
                    <span class="badge info">Mac / Linux 进阶</span>
                  </div>
                  <p class="action-desc">在电脑上拖动滑块分好 Android / Linux / macOS 空间，打包成离线刷机包一次写入。</p>
                  <div class="tag-row">
                    <span class="mini-tag">自由比例滑块</span>
                    <span class="mini-tag">含 Linux 三系统</span>
                    <span class="mini-tag">可留存离线包</span>
                  </div>
                </div>
                <div class="action-chevron" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
                </div>
              </button>

              <button type="button" class="action-card" data-mode="update_macos">
                <div class="action-icon ic-green" aria-hidden="true">
                  <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
                    <path d="M12 19V5"></path>
                    <path d="M6 11l6-6 6 6"></path>
                    <path d="M5 19h14"></path>
                  </svg>
                </div>
                <div class="action-body">
                  <div class="action-title-row">
                    <h3>无损升级已装好的 macOS</h3>
                    <span class="badge info">约 1 分钟</span>
                  </div>
                  <p class="action-desc">局域网直推新版内核与驱动，保留全部文件与软件，异常启动自动回滚旧版。</p>
                  <div class="tag-row">
                    <span class="mini-tag">免进 9008</span>
                    <span class="mini-tag">数据全保留</span>
                  </div>
                </div>
                <div class="action-chevron" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
                </div>
              </button>

              <button type="button" class="action-card" data-mode="reset_boot_guard">
                <div class="action-icon ic-blue" aria-hidden="true">
                  <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
                    <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"></path>
                    <path d="M9 12l2 2 4-4"></path>
                  </svg>
                </div>
                <div class="action-body">
                  <div class="action-title-row">
                    <h3>进不去 macOS / 提示 Not Found？一键修复</h3>
                    <span class="badge info">无损 · 5 秒</span>
                  </div>
                  <p class="action-desc">开机点 macOS 没有白条、立刻弹出 <code>'macOS' returned: Not Found</code> 时点这里。全自动解除开机锁定，不丢任何文件。</p>
                  <div class="tag-row">
                    <span class="mini-tag">数据全保留</span>
                    <span class="mini-tag">自动识别分区</span>
                    <span class="mini-tag">修完自动开机</span>
                  </div>
                </div>
                <div class="action-chevron" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
                </div>
              </button>

              <button type="button" class="action-card" data-mode="restore_android">
                <div class="action-icon ic-orange" aria-hidden="true">
                  <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round">
                    <path d="M3 12a9 9 0 1 0 3-6.7L3 8"></path>
                    <path d="M3 3v5h5"></path>
                  </svg>
                </div>
                <div class="action-body">
                  <div class="action-title-row">
                    <h3>恢复原厂安卓系统</h3>
                    <span class="badge warn">随时可退</span>
                  </div>
                  <p class="action-desc">将备份的原厂引导与分区表写回平板并逐字节校验，全部空间还给原厂安卓。</p>
                  <div class="tag-row">
                    <span class="mini-tag">1 分钟还原</span>
                    <span class="mini-tag">逐字节回读校验</span>
                  </div>
                </div>
                <div class="action-chevron" aria-hidden="true">
                  <svg width="16" height="16" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M6 3.5L10.5 8 6 12.5"/></svg>
                </div>
              </button>
              <button type="button" class="btn" data-mode="clean_slot">清理系统分区与 A / B 引导</button>
              <button type="button" class="btn" data-mode="clean_gpt">清理脏分区表（恢复原厂 16 分区布局）</button>
              <button type="button" class="btn" data-mode="repair_shared_data">修复旧版共享盘（解决切安卓 CrashDump）</button>
              <button type="button" class="btn" data-mode="upgrade_stage0">修复进不去安卓 Recovery（无损升级双系统引导）</button>
            </div>

            <div id="win-note" class="callout hidden" style="margin-top: 12px; font-size: 12px; color: var(--text-2);">
              <strong>Windows 已自动精简为全原生可用流程</strong>：装新系统、重装或升级 macOS 均通过第一项「平板 3K 触控安装器」完成（免装 Linux / WSL2 / 固件提取）。如需电脑端离线组装，可在 WSL2(KVM) 中运行 <code>python3 elden.py</code>。
            </div>
          </section>

          <!-- PAGE 2: Smart Guided Preparation & Backup -->
          <section id="page-prep" class="step-stage hidden">
            <div class="panel-head">
              <h2 id="prep-title">连接平板并准备好原厂备份</h2>
              <p id="prep-desc">公开 AOSP 绿锁密钥已内置免下载，按上方蓝条提示一步一步完成即可。</p>
            </div>

            <div class="coach-bar" id="coach-prep">
              <div class="coach-main">
                <span class="coach-dot" id="coach-prep-dot">1</span>
                <span id="coach-prep-text">正在检查已选文件与 9008 连接状态…</span>
              </div>
              <button type="button" class="btn sm hidden" id="btn-coach-action"></button>
            </div>

            <div id="env-missing-box" class="callout warn hidden"></div>

            <!-- Beginner-first plain-language guide (ONLY shown in reset_boot_guard!) -->
            <div id="boot-guard-guide" class="callout ok hidden" style="margin-bottom: 12px;">
              <strong>别慌，你的 macOS、安卓和所有文件都完好无损！</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.6;">
                当平板连续 2 次没正常进入 macOS（例如中途断电、强行关机或上次中断）时，开机保护会自动锁住 macOS 入口，点 macOS 就会立刻弹出 <code>'macOS' returned: Not Found</code>。<br>
                <strong>接下来只需 2 步：</strong>① 确认下方已选好 9008 引导文件（以前装过会自动填好；没选过点「从线刷包目录导入」自动找）；② 把平板彻底关机，<strong>只按住「音量加」插长边口</strong>连电脑，亮绿灯后点右下角<strong>「一键自动检测并修复」</strong>，约 5 秒自动修好并重启！
              </span>
            </div>

            <!-- Plain-language guide (ONLY shown in repair_shared_data!) -->
            <div id="shared-data-guide" class="callout ok hidden" style="margin-bottom: 12px;">
              <strong>5 秒无损修好切安卓 CrashDump，完全保留双系统与所有文件！</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.6;">
                旧版多系统划出的跨系统共享盘（<code>shared_data</code>）误用了 <code>0700</code> 分区类型，会与 <code>modem_a</code> 冲突导致切回安卓触发 <code>remoteproc-spss</code> CrashDump。<br>
                本工具<strong>仅修改这 1 个分区的 16 字节类型 GUID</strong>，只写 44 KiB GPT 主尾表，<code>sda1..sda15</code> 保护区、引导与双系统数据逐字节不动，修完逐字节回读校验并自动重启。
              </span>
            </div>

            <!-- Plain-language guide (ONLY shown in upgrade_stage0!) -->
            <div id="stage0-upgrade-guide" class="callout ok hidden" style="margin-bottom: 12px;">
              <strong>10 秒无损升级双系统引导，彻底解决进不去安卓 Recovery！</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.6;">
                旧版双系统开机分流引导会把 Fastboot 选择 <code>Recovery mode</code> 误判为普通开机并弹回双系统菜单，且平板机内 macOS 在线更新不会替换这一层。<br>
                本工具会<strong>直接从平板当前活动槽备份并无损剥离原安卓内核</strong>（无需用户自备原厂引导），整套换入最新正式版双系统引导并按原签名模式重签回写，<strong>只改单个引导分区、完全不碰分区表与双系统数据</strong>，完成后逐字节回读并自动重启。
              </span>
            </div>

            <!-- 9008 guide & one-click backup -->
            <div class="card" id="sec-firehose">
              <div class="card-head">
                <h3>① 连接平板（高通 9008 模式）并选好引导文件</h3>
                <div style="display:flex; gap:6px; align-items:center;">
                  <button type="button" class="btn sm hidden" id="btn-install-win-drv-hdr">安装/修复 9008 驱动</button>
                  <button type="button" class="btn sm" id="btn-refresh-edl">手动刷新</button>
                </div>
              </div>

              <div class="callout warn hidden" id="win-driver-box" style="margin-bottom:10px;">
                <div style="display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:10px;">
                  <div>
                    <strong id="win-driver-title" style="font-size:12.5px;">未检测到高通官方 9008 驱动（免 Zadig）</strong>
                    <div class="hint" id="win-driver-msg">已内置微软 WHQL 签名高通 WinUSB 驱动，点右侧按钮约 2 秒静默安装后即可直接读写 9008。</div>
                  </div>
                  <button type="button" class="btn primary sm" id="btn-install-win-drv">一键安装 9008 驱动</button>
                </div>
              </div>

              <div class="edl-radar" id="edl-radar-prep">
                <div class="edl-radar-main">
                  <span class="radar-dot" aria-hidden="true"></span>
                  <div id="edl-radar-prep-text"><strong>正在实时监听高通 9008 连接…</strong> 按下方 3 步插线后会自动亮绿灯解锁。</div>
                </div>
              </div>

              <div class="edl-steps">
                <div class="edl-step"><b>1. 彻底关机</b>长按「电源 + 音量减」约 10 秒，黑屏后松手</div>
                <div class="edl-step"><b>2. 按住音量加插线</b>只按住「音量加」不放，数据线直连电脑 USB 口</div>
                <div class="edl-step"><b>3. 左下亮绿灯</b>保持 3～5 秒松手（黑屏正常），左下亮绿灯即连上</div>
              </div>

              <div class="field">
                <label for="inp-firehose">9008 引导文件（Firehose）</label>
                <div class="input-row">
                  <input type="text" id="inp-firehose" aria-describedby="firehose-status" placeholder="选取 prog_firehose_ddr.elf 或 xbl_s_devprg_ns.melf">
                  <button type="button" class="btn" data-pick="inp-firehose" data-kind="file">选取…</button>
                </div>
                <div id="firehose-status" class="hint hidden" role="status" aria-live="polite"></div>
                <div class="hint">
                  没有这个文件？请到 <strong>QQ 交流群 1139398175 群文件</strong>下载 <code>TB322FC</code> 专用 9008 引导文件（或从联想官方 Software Fix 线刷包解压获取）；已解锁 BL 同样推荐选取此文件并进 9008 一键6 秒直刷（留空不选则制备安装器镜像供手动 Fastboot 启动）。
                </div>
              </div>

              <div id="backup-row" style="display:flex; flex-wrap:wrap; align-items:center; justify-content:space-between; gap:10px; padding-top:10px; border-top:1px solid var(--divider); margin-top:10px;">
                <div>
                  <strong style="font-size:12.5px;">还没有原厂备份？直接点右侧一键只读备份</strong>
                  <div class="hint">纯只读、零风险，备份完成后平板保持在 9008 不重启，路径自动回填。</div>
                </div>
                <div style="display:flex; gap:8px;">
                  <button type="button" class="btn primary sm" id="btn-backup-run">一键只读备份</button>
                </div>
              </div>

              <!-- Inline Step-2 Backup Progress (NEVER jumps to Step 3!) -->
              <div id="backup-inline-box" class="hidden" style="margin-top:10px; padding-top:10px; border-top:1px solid var(--divider);">
                <div style="display:flex; justify-content:space-between; font-size:12px; margin-bottom:5px;">
                  <span id="backup-inline-label">正在备份…</span>
                  <span id="backup-inline-pct" style="color:var(--text-2); font-variant-numeric:tabular-nums;">0%</span>
                </div>
                <progress id="backup-inline-prog" max="100" value="0"></progress>
                <div id="backup-inline-msg" class="callout ok hidden" style="margin-top:8px; margin-bottom:0;"></div>
              </div>
            </div>

            <!-- Backup file pickers -->
            <div class="card" id="sec-backups">
              <div class="card-head">
                <h3>② 确认原厂备份文件（选好自动核验）</h3>
                <button type="button" class="btn sm" id="btn-import-rom-dir">从线刷包目录导入…</button>
              </div>

              <div class="callout" style="font-size:12px; margin-bottom:11px;">
                <strong>手头有解压好的 9008 线刷包或备份文件夹？</strong>点右上角「从线刷包目录导入…」可一次自动填齐引导与分区表。<br>
                <span style="color:var(--text-2);">想刷橘子（OriginOS）/ ColorOS + macOS 双系统：请先按移植包教程自行刷好并开机进桌面，再回到这里用「一键只读备份」即可。</span>
              </div>

              <div id="rom-import-msg" class="callout ok hidden" style="margin-bottom:11px;"></div>

              <div class="field" id="fld-stock-boot">
                <label for="inp-stock-boot">原厂引导备份（boot_a.img，约 96 MB）</label>
                <div class="input-row">
                  <input type="text" id="inp-stock-boot" placeholder="选取原厂 boot_a.img">
                  <button type="button" class="btn" data-pick="inp-stock-boot" data-kind="file">选取…</button>
                </div>
              </div>

              <div class="field" id="fld-gpt0">
                <label for="inp-gpt0">本机主分区表（gpt_main0.bin）</label>
                <div class="input-row">
                  <input type="text" id="inp-gpt0" placeholder="选取本机 gpt_main0.bin">
                  <button type="button" class="btn" data-pick="inp-gpt0" data-kind="file">选取…</button>
                </div>
              </div>

              <div class="field hidden" id="fld-gpt0-bak">
                <label for="inp-gpt0-bak">本机尾部分区表（gpt_backup0.bin，可选）</label>
                <div class="input-row">
                  <input type="text" id="inp-gpt0-bak" placeholder="可选：选取 gpt_backup0.bin">
                  <button type="button" class="btn" data-pick="inp-gpt0-bak" data-kind="file">选取…</button>
                </div>
              </div>

              <!-- Restore option inline so restore is 3 steps flat -->
              <div class="hidden" id="inline-restore-opt" style="padding-top:8px; border-top:1px solid var(--divider); margin-top:8px;">
                <label class="check-label">
                  <input type="checkbox" id="chk-restore-gpt" checked>
                  <span><span>同时恢复原厂分区表，把全部存储空间完整还给原厂安卓（推荐）</span></span>
                </label>
              </div>

              <details style="margin-top: 8px;">
                <summary>高级选项：B 槽机型或已解锁 Bootloader</summary>
                <div style="margin-top: 10px;">
                  <div class="field">
                    <label for="sel-slot">当前安卓激活槽位</label>
                    <select id="sel-slot">
                      <option value="a">A 槽（默认 boot_a）</option>
                      <option value="b">B 槽（boot_b，需提供 gpt_main4.bin）</option>
                    </select>
                  </div>
                  <div class="field hidden" id="fld-gpt4">
                    <label for="inp-gpt4">本机 gpt_main4.bin（B 槽必选）</label>
                    <div class="input-row">
                      <input type="text" id="inp-gpt4" placeholder="选取 gpt_main4.bin">
                      <button type="button" class="btn" data-pick="inp-gpt4" data-kind="file">选取…</button>
                    </div>
                  </div>
                  <label class="check-label">
                    <input type="checkbox" id="chk-unlocked-bl">
                    <span><span>我的平板已解锁 Bootloader（跳过绿锁签名）</span></span>
                  </label>
                </div>
              </details>

              <div id="inspect-result" class="callout ok hidden" style="margin-top: 10px; margin-bottom: 0;"></div>
              <div id="boot-rescue-box" class="callout warn hidden" style="margin-top: 10px; margin-bottom: 0;"></div>

              <!-- Auto-revealed ONLY when ZUXOS .259/.358 Lenovo OEM key is detected on locked BL -->
              <div id="oem-resign-card" class="callout warn hidden" style="margin-top: 10px; margin-bottom: 0;">
                <div style="font-weight:600; margin-bottom:6px;">检测到 ZUXOS .259 / .358 联想正式签名：已自动切换「免降级替换签名链」</div>
                <div style="font-size:12px; color:var(--text-2); margin-bottom:9px;">
                  无需降级整机、不碰安卓数据！一键备份已自动保存本机 <code>vbmeta</code> 与 <code>abl</code>（随时可回退）。把旧版绿锁 <code>abl.elf</code> / <code>abl.img</code>（约 1 MB，QQ 群 <strong>1139398175</strong> 群文件下载）和 9008 引导放同一文件夹会自动识别，也可手动选取（注意：它不是上面的 <code>prog_firehose_ddr.elf</code>）。
                </div>
                <div class="field" style="margin-bottom:8px;">
                  <label for="inp-testkey-abl">旧版绿锁开机引导（abl.elf 或 abl.img，约 1 MB，来自 .073 / .096 / .138）</label>
                  <div class="input-row">
                    <input type="text" id="inp-testkey-abl" placeholder="同目录自动识别，或手动选取 abl.elf / abl.img">
                    <button type="button" class="btn" data-pick="inp-testkey-abl" data-kind="file">选取…</button>
                  </div>
                </div>
                <div class="field" style="margin-bottom:4px;">
                  <label for="inp-stock-vbmeta">本机校验分区备份（vbmeta_a.img，一键备份已自动填入）</label>
                  <div class="input-row">
                    <input type="text" id="inp-stock-vbmeta" placeholder="自动填入或选取 vbmeta_a.img">
                    <button type="button" class="btn" data-pick="inp-stock-vbmeta" data-kind="file">选取…</button>
                  </div>
                </div>
                <div id="oem-abl-status" style="font-size:12px; margin-top:6px;"></div>
              </div>
            </div>

            <!-- Update-only inline config (3 steps flat!) -->
            <div class="card hidden" id="sec-update-inputs">
              <div class="card-head"><h3>确认上次安装缓存与推送方式</h3></div>
              <div class="field">
                <label for="inp-upd-fw">本机 10 个专有固件目录</label>
                <div class="input-row">
                  <input type="text" id="inp-upd-fw" placeholder="选取固件文件夹">
                  <button type="button" class="btn" data-pick="inp-upd-fw" data-kind="dir">选取…</button>
                </div>
              </div>
              <div class="field">
                <label for="inp-upd-disk">上次组装缓存的系统盘（disk.img）</label>
                <div class="input-row">
                  <input type="text" id="inp-upd-disk" placeholder="选取 disk.img">
                  <button type="button" class="btn" data-pick="inp-upd-disk" data-kind="file">选取…</button>
                </div>
              </div>
              <div class="field">
                <label for="inp-upd-inv">系统清单元数据（root-inventory.json）</label>
                <div class="input-row">
                  <input type="text" id="inp-upd-inv" placeholder="选取 root-inventory.json">
                  <button type="button" class="btn" data-pick="inp-upd-inv" data-kind="file">选取…</button>
                </div>
              </div>
              <div class="field" style="padding-top:8px; border-top:1px solid var(--divider);">
                <label for="sel-ota-channel">推送方式</label>
                <select id="sel-ota-channel">
                  <option value="ssh" selected>Wi-Fi / 局域网 SSH 机内原子更新（推荐）</option>
                  <option value="dbg3">SSH 传输，USB 调试串口（DBG3）执行更新</option>
                  <option value="local_only">仅本地生成新版 BOOT.BIN</option>
                </select>
              </div>
              <div class="field" id="fld-ssh-host">
                <label for="inp-ssh-host">平板 SSH 地址</label>
                <input type="text" id="inp-ssh-host" value="erhai@Lenovo-Legion-Y700-Gen-4.local">
              </div>
              <label class="check-label">
                <input type="checkbox" id="chk-ota-reboot" checked>
                <span><span>校验通过后自动重启生效（旧版自动保留，失败自动回滚）</span></span>
              </label>
            </div>
          </section>

          <!-- PAGE 3: PC Custom Multi-OS Ratio & Firmware (ONLY shown in pc_install!) -->
          <section id="page-layout" class="step-stage hidden">
            <div class="panel-head">
              <h2>选择系统组合，拖动滑块分空间</h2>
              <p>颜色条会实时显示各系统大小，剩余空间自动分配给 macOS。</p>
            </div>

            <div class="coach-bar" id="coach-layout">
              <div class="coach-main">
                <span class="coach-dot" id="coach-layout-dot">2</span>
                <span id="coach-layout-text">选好系统组合与比例，再选定下方 10 固件目录即可继续。</span>
              </div>
            </div>

            <div class="grid-3" id="os-cards" style="margin-bottom: 12px;">
              <button type="button" class="choice-card selected" data-preset="android-macos">
                <span class="badge">推荐</span>
                <h3>Android + macOS</h3>
                <p>保留原厂安卓，开机 3K 触控切换双系统。</p>
              </button>
              <button type="button" class="choice-card" data-preset="android-linux-macos">
                <span class="badge info">全能三系统</span>
                <h3>Android + Linux + macOS</h3>
                <p>自动注入本机固件的 Mainline Linux 三系统。</p>
              </button>
              <button type="button" class="choice-card" data-preset="macos-only">
                <span class="badge info">空间最大</span>
                <h3>纯单系统 macOS</h3>
                <p>全部空间留给 macOS，仍可随时还原安卓。</p>
              </button>
            </div>

            <div class="card" id="sec-sliders">
              <div class="card-head">
                <h3>自定义空间比例</h3>
                <select id="sel-sku" style="width:auto; height:26px; font-size:12px;">
                  <option value="256">256 GB（约 210 GiB）</option>
                  <option value="512" selected>512 GB（约 448 GiB）</option>
                  <option value="1024">1 TB（约 926 GiB）</option>
                </select>
              </div>

              <div class="segmented" role="group" aria-label="快捷比例方案">
                <button type="button" class="active" data-ratio="balanced">均衡推荐</button>
                <button type="button" data-ratio="macos_big">macOS 留大</button>
                <button type="button" data-ratio="android_big">安卓留大</button>
              </div>

              <div class="storage-bar" id="storage-bar" aria-label="磁盘空间分配预览"></div>
              <div class="legend" id="storage-legend"></div>

              <div id="slider-android-wrap" class="slider-row">
                <label for="rng-android">Android 空间</label>
                <input type="range" id="rng-android" min="16" max="320" step="8" value="128">
                <strong id="val-android">128 GiB</strong>
              </div>

              <div id="slider-linux-wrap" class="slider-row hidden">
                <label for="rng-linux">Linux 空间</label>
                <input type="range" id="rng-linux" min="32" max="256" step="8" value="96">
                <strong id="val-linux">96 GiB</strong>
              </div>

              <div id="slider-shared-wrap" class="slider-row">
                <label for="rng-shared">跨系统共享盘</label>
                <input type="range" id="rng-shared" min="0" max="128" step="8" value="0">
                <strong id="val-shared">不划分</strong>
              </div>

              <label class="check-label hidden" id="lbl-linux-rootfs" style="margin-top:10px;">
                <input type="checkbox" id="chk-linux-rootfs" checked>
                <span><span>自动下载零固件 Linux 7.3.6 预构建包并注入本机固件，打包直刷镜像（推荐）</span></span>
              </label>
            </div>

            <div class="card">
              <div class="card-head"><h3>本机固件与 macOS 开机账户</h3></div>
              <div class="field">
                <label for="inp-fw-dir">本机提取的 10 个专有固件目录（必填）</label>
                <div class="input-row">
                  <input type="text" id="inp-fw-dir" placeholder="选取固件文件夹">
                  <button type="button" class="btn" data-pick="inp-fw-dir" data-kind="dir">选取…</button>
                </div>
              </div>
              <div class="field">
                <label for="inp-sensors">传感器校准包 erhai-sensors.pack（可选，自动旋屏与自动亮度）</label>
                <div class="input-row">
                  <input type="text" id="inp-sensors" placeholder="留空将自动从固件目录查找">
                  <button type="button" class="btn" data-pick="inp-sensors" data-kind="file">选取…</button>
                </div>
              </div>
              <div class="grid-3">
                <div class="field">
                  <label for="sel-ram">平板内存规格</label>
                  <select id="sel-ram">
                    <option value="16" selected>16 GB 内存</option>
                    <option value="12">12 GB 内存</option>
                  </select>
                </div>
                <div class="field">
                  <label for="inp-mac-user">macOS 用户名</label>
                  <input type="text" id="inp-mac-user" value="y700">
                </div>
                <div class="field">
                  <label for="inp-mac-pass">macOS 开机密码</label>
                  <input type="text" id="inp-mac-pass" value="123456">
                </div>
              </div>
            </div>
          </section>

          <!-- PAGE 4: Review & Execute -->
          <section id="page-run" class="step-stage hidden">
            <div class="panel-head">
              <h2 id="run-title">最后核对，点一下开始</h2>
              <p id="run-desc">点击下方按钮后会自动先完成安全模拟校验，确认无误后再写入平板。</p>
            </div>

            <div id="slot-picker" class="card hidden">
              <div class="card-head"><h3>移除分区表项</h3><span class="hint">可多选 · 原空间转为未分配空闲区，不会自动扩容安卓或 macOS</span></div>
              <div id="slot-partitions"></div>
              <div class="card-head" style="margin-top:16px"><h3>清空备用引导</h3><span class="hint">可选 · 同步标为不可启动 · 再点一次取消</span></div>
              <div class="kv-grid" id="slot-options"></div>
            </div>
            <div id="tablet-next-preview" class="callout ok hidden">
              <strong>6 秒刷入后会发生什么？</strong><br>
              平板自动重启约 16 秒后，屏幕直接进入 3K 中文触控界面：自动读取本机固件 → 点选双/三/单系统并调比例 → 连 Wi-Fi 全自动装齐！
            </div>
            <div id="boot-guard-next-guide" class="callout ok hidden">
              <strong>✓ 修复完成！接下来平板上会发生什么？</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.65;">
                1. 平板正在自动重启，约 10 秒后会重新出现开机系统选择画面；<br>
                2. 直接点 <strong>macOS</strong>，这次会正常出现白色进度条并进入登录界面（系统与个人文件全部保留）；<br>
                3. <strong>温馨提醒</strong>：看到白色进度条时请保持电量充足、耐心等待 1～2 分钟，中途不要强行关机；进入登录界面后系统会自动解除计数；<br>
                4. 如果点 macOS 后<strong>出现了白色进度条但跑完又重启</strong>（不再是秒报 Not Found），说明系统盘需要修复，请返回首页点「给新平板装系统」→ 在平板屏幕上选「更新 / 重装 macOS」。
              </span>
            </div>
            <div id="shared-data-next-guide" class="callout ok hidden">
              <strong>✓ 旧版共享盘已无损修复！平板正在自动重启</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.65;">
                已仅修正 <code>shared_data</code> 的 16 字节分区类型并完成 44 KiB GPT 主尾表回读校验，原厂保护区与 macOS / Android 全部数据完好保留。现在可在开机菜单正常切回安卓，不再触发 <code>remoteproc-spss</code> CrashDump。
              </span>
            </div>
            <div id="stage0-upgrade-next-guide" class="callout ok hidden">
              <strong>✓ 双系统引导已无损升级！平板正在自动重启</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.65;">
                已保留你原有的安卓内核并换入最新正式版双系统引导，完成 96 MiB 逐字节回读校验（分区表及 macOS / 安卓数据全部完好）。现在开机在双系统菜单进入 Fastboot 后选 <strong>Recovery mode</strong>，即可直接进入安卓原厂 Recovery。
              </span>
            </div>
            <div id="pc-recovery-next-guide" class="callout warn hidden">
              <strong>首次切回安卓必看 · 免盲按组合键进原厂 Recovery 两步法</strong><br>
              <span style="font-size:12px; color:var(--text-2); line-height:1.65;">
                安卓数据区缩小后，首次进入安卓前需在原厂 Recovery 执行一次 <strong>Wipe data/factory reset</strong>（若直接切安卓卡在拯救者动画，或因插着线 VBUS 导致手按组合键失败，请按下面两步走）：<br>
                1. 先开机进入 macOS（或在开机 UniXNU 菜单选 Fastboot），在 macOS 终端运行 <code>sudo /usr/local/bin/boot-switch next fastboot &amp;&amp; sudo reboot</code>（通过硬件寄存器 100% 稳定停在 Fastboot 界面）；<br>
                2. 在 Fastboot 界面按音量键选 <strong>Recovery mode</strong>、按电源键确认，进入联想原厂 Recovery 执行 <strong>Wipe data/factory reset</strong> 后重启即可正常进入安卓（若旧版双系统引导将 Recovery 弹回开机菜单，可先在菜单点一次 Android 试探直通，或按手册 §7.6.1 仅临时刷回原厂 boot 完成双清后再刷回双系统 boot，保留 macOS）；若新版 ZUXOS（如 Android 17 2.5.10.038）原厂 Recovery 报 <code>/metadata</code> 格式化失败或双清后仍卡开机动画，可在已解锁环境下进 Fastboot 执行 <code>fastboot -w</code>，或按排障手册重新初始化 userdata/metadata！
              </span>
            </div>

            <div class="card">
              <div class="card-head"><h3>即将执行的清单</h3></div>
              <div id="review-kv" class="kv-grid"></div>
              <div class="callout ok" style="margin-bottom: 0;">
                <strong>安全红线已锁定</strong>：原厂底层关键保护分区全程禁止写入；正式写机前强制通过模拟干跑校验。
              </div>
            </div>

            <div id="edl-radar-run" class="edl-radar hidden">
              <div class="edl-radar-main">
                <span class="radar-dot" aria-hidden="true"></span>
                <div id="edl-radar-run-text"><strong>等待平板连接高通 9008 模式…</strong> 关机后按住「音量加」直连 USB，检测到 9008 后自动解锁右下角刷入按钮。</div>
              </div>
              <div style="display:flex; gap:6px; align-items:center; flex-shrink:0;">
                <button type="button" class="btn primary sm hidden" id="btn-install-win-drv-run">一键切换 WinUSB 驱动</button>
                <button type="button" class="btn sm" id="btn-refresh-edl-run">刷新检测</button>
              </div>
            </div>

            <div id="job-panel" class="card hidden">
              <div class="card-head">
                <h3 id="job-step-label">准备中…</h3>
                <div style="display:flex; align-items:center; gap:8px;">
                  <button type="button" class="btn sm hidden" id="btn-open-out">在访达中显示</button>
                  <span id="job-percent" style="font-size:12px; color:var(--text-2); font-variant-numeric:tabular-nums;">0%</span>
                </div>
              </div>
              <progress id="job-progress" max="100" value="0"></progress>
              <div id="job-banner" class="callout hidden" style="margin-top:10px; margin-bottom:0;"></div>
              <details id="log-details" open style="margin-top:10px;">
                <summary>查看实时执行日志</summary>
                <pre class="logbox" id="job-log"></pre>
              </details>
            </div>
          </section>
        </div>
      </main>

      <!-- Pinned Fixed-Position Bottom Action Bar (Primary button NEVER jumps around!) -->
      <footer class="bottom-bar">
        <button type="button" class="btn hidden" id="btn-prev">← 返回上一步</button>
        <span id="bottom-hint" class="hint" style="margin:0;">点选上方任意卡片直接开始 · 随时可返回</span>
        <div style="display:flex; gap:8px; align-items:center;">
          <button type="button" class="btn danger hidden" id="btn-cancel-job">中止任务</button>
          <button type="button" class="btn primary hidden" id="btn-next">下一步 →</button>
        </div>
      </footer>
    </div>
  </div>

  <!-- Native Modal Sheet: Safety Confirmation -->
  <dialog id="dlg-confirm" aria-labelledby="dlg-confirm-title">
    <h3 id="dlg-confirm-title">开始写入平板前，请确认 3 项安全条件</h3>
    <p id="android-resize-note" class="hidden">安卓分区缩小后，首次进入安卓前需在原厂 Recovery 执行 Format data（Wipe data/factory reset），清空安卓个人数据，请先备份照片和文件。若后续卡安卓动画或盲按按键失败，可先开机进 macOS 执行 <code>sudo /usr/local/bin/boot-switch next fastboot &amp;&amp; sudo reboot</code> 进 Fastboot，再用音量键选 Recovery mode 电源键确认（旧版引导若被弹回开机菜单，参见手册 §7.6.1 仅临时刷回原厂 boot 完成双清；若新版 ZUXOS 原厂 Recovery 报 <code>/metadata</code> 格式化错误或双清后仍卡开机动画，可在已解锁环境下进 Fastboot 执行 <code>fastboot -w</code> 或按排障手册重新初始化 userdata/metadata）。</p>
    <p id="clean-gpt-note" class="callout danger hidden"></p>
    <label class="check-label">
      <input type="checkbox" class="confirm-chk">
      <span><span>平板电量 ≥ 50%，数据线直连电脑原生 USB 口（勿经过扩展坞）</span></span>
    </label>
    <label class="check-label">
      <input type="checkbox" class="confirm-chk">
      <span><span>已留存原厂备份，写入过程中不拔线、不强制重启</span></span>
    </label>
    <label class="check-label">
      <input type="checkbox" class="confirm-chk">
      <span id="confirm-scope">我已核对上方摘要，确认开始本次操作</span>
    </label>
    <div class="dialog-actions">
      <button type="button" class="btn" id="btn-dlg-cancel" autofocus>先取消</button>
      <button type="button" class="btn primary" id="btn-dlg-ok" disabled>确认开始</button>
    </div>
  </dialog>

  <!-- Native Modal Sheet: Mirror Settings -->
  <dialog id="dlg-mirror" aria-labelledby="dlg-mirror-title">
    <h3 id="dlg-mirror-title">网络下载加速与镜像设置</h3>
    <p style="margin:0 0 12px; font-size:12.5px; color:var(--text-2);">
      安装器和预编译包会优先使用所选线路，下载或校验失败时自动换源。自定义、代理和离线模式按你的选择执行。
    </p>
    <div class="field">
      <label for="sel-mirror-mode">选择下载线路</label>
      <select id="sel-mirror-mode"></select>
    </div>
    <div class="field hidden" id="fld-mirror-custom">
      <label for="inp-mirror-custom">自定义 GitHub 加速前缀</label>
      <input type="text" id="inp-mirror-custom" placeholder="例如 https://gh-proxy.org/">
    </div>
    <div class="field hidden" id="fld-mirror-proxy">
      <label for="inp-mirror-proxy">本地代理地址</label>
      <input type="text" id="inp-mirror-proxy" placeholder="例如 http://127.0.0.1:7890">
    </div>
    <div style="display:flex; gap:8px; margin:10px 0; align-items:center;">
      <button type="button" class="btn sm" id="btn-probe-mirrors">一键测速</button>
      <span id="probe-status" class="hint" style="margin:0;"></span>
    </div>
    <div id="probe-results" style="font-size:12px;"></div>
    <div class="dialog-actions">
      <button type="button" class="btn" id="btn-mirror-close" autofocus>关闭</button>
      <button type="button" class="btn primary" id="btn-mirror-save">保存</button>
    </div>
  </dialog>

  <!-- Native Modal Sheet: Toolbox -->
  <dialog id="dlg-tools" aria-labelledby="dlg-tools-title">
    <h3 id="dlg-tools-title">工具箱、干净清理与排错日志</h3>
    <p style="margin:0 0 12px; font-size:12.5px; color:var(--text-2);">
      平板进入 macOS 后可通过 SSH 传输文件。清理下载缓存会保留原厂备份。
    </p>
    <div class="field">
      <label for="inp-tool-ssh">平板 SSH 地址</label>
      <input type="text" id="inp-tool-ssh" value="erhai@Lenovo-Legion-Y700-Gen-4.local">
    </div>
    <div style="display:flex; flex-wrap:wrap; gap:8px; margin-top:10px;">
      <button type="button" class="btn primary sm" id="btn-tool-toolkit">同步状态中心到平板</button>
      <button type="button" class="btn sm" id="btn-tool-blackbox">拉取 macOS 黑匣子日志（仅已进 macOS 后用）</button>
      <button type="button" class="btn sm" id="btn-clean-cache">一键清理旧缓存（保留备份）</button>
      <button type="button" class="btn sm" id="btn-tool-ai-report">复制 AI 排障诊断包</button>
      <button type="button" class="btn sm hidden" id="btn-tool-revert-com">一键切回原 COM 9008 驱动（给刷机匣/QFIL用）</button>
    </div>
    <div id="clean-cache-msg" class="callout ok hidden" style="margin-top:10px; margin-bottom:0;"></div>
    <div class="callout" style="margin-top:12px; margin-bottom:0; font-size:12px;">
      <strong>想彻底清理平板再重新装机？</strong><br>
      ① 已有旧 macOS 分区想<strong>保留安卓数据</strong>：直接走「给新平板装系统」，进平板后选<strong>「重装 macOS」</strong>即可不动安卓；<br>
      ② 想<strong>彻底推倒重来 / 恢复满容量</strong>：先用首页第 4 项「恢复原厂安卓系统」，再点「给新平板装系统」。
    </div>
    <div class="dialog-actions">
      <button type="button" class="btn" id="btn-tools-close" autofocus>关闭</button>
    </div>
  </dialog>

  <!-- Fallback Modal Sheet: Manual Copy for AI Diagnostic Prompt -->
  <dialog id="dlg-ai-report" aria-labelledby="dlg-ai-report-title">
    <h3 id="dlg-ai-report-title">已生成脱敏 AI 排障诊断包</h3>
    <p id="ai-report-dlg-status" style="margin:0 0 8px; font-size:12.5px; color:var(--text-2);">
      已自动隐藏本地路径、序列号与 IP，可直接全选复制并粘贴给 DeepSeek / ChatGPT / Claude / 豆包获取下一步操作。
    </p>
    <textarea id="txt-ai-report" readonly rows="14" style="width:100%; font-family:ui-monospace,SFMono-Regular,Menlo,monospace; font-size:11.5px; line-height:1.45; padding:8px; border-radius:8px; border:1px solid var(--divider); background:var(--field-bg); color:var(--text); resize:vertical;"></textarea>
    <div class="dialog-actions">
      <button type="button" class="btn" id="btn-ai-report-select">全选文本</button>
      <button type="button" class="btn primary" id="btn-ai-report-close" autofocus>关闭</button>
    </div>
  </dialog>

  <script>
    const TOKEN = {token_json};
    const RELEASE_TAG = {tag_json};
    const NATIVE_BRIDGE = (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.eldenNative) || null;
    const WIN_BRIDGE = (window.chrome && window.chrome.webview) || null;
    if (NATIVE_BRIDGE) document.body.classList.add('native-mac');

    // Route-aware dynamic flows: eliminate empty click-through pages!
    const FLOWS = {{
      tablet_installer: [
        {{ id: 'home', title: '选择操作', sub: '点卡片直接开始' }},
        {{ id: 'prep', title: '连接与备份', sub: '9008 与原厂引导' }},
        {{ id: 'run',  title: '6 秒刷入', sub: '安全干跑与写入' }},
      ],
      pc_install: [
        {{ id: 'home',   title: '选择操作', sub: '点卡片直接开始' }},
        {{ id: 'prep',   title: '连接与备份', sub: '9008 与原厂文件' }},
        {{ id: 'layout', title: '系统与空间', sub: '拖滑块调比例' }},
        {{ id: 'run',    title: '打包并刷入', sub: '安全干跑与进度' }},
      ],
      update_macos: [
        {{ id: 'home', title: '选择操作', sub: '点卡片直接开始' }},
        {{ id: 'prep', title: '缓存与地址', sub: '固件与推送通道' }},
        {{ id: 'run',  title: '1 分钟升级', sub: '无损推送与回滚' }},
      ],
      clean_slot: [
        {{ id: 'home', title: '选择操作', sub: '清理系统分区与引导' }},
        {{ id: 'prep', title: '连接平板', sub: '只读检测分区和引导' }},
        {{ id: 'run', title: '选择清理范围', sub: '分区与引导可独立选择' }},
      ],
      clean_gpt: [
        {{ id: 'home', title: '选择操作', sub: '清理脏分区表' }},
        {{ id: 'prep', title: '连接平板', sub: '只读备份主表和尾表' }},
        {{ id: 'run', title: '确认清理', sub: '重建分区表并回读' }},
      ],
      reset_boot_guard: [
        {{ id: 'home', title: '选择操作', sub: '修复 macOS Not Found' }},
        {{ id: 'prep', title: '连线并一键修复', sub: '自动识别并无损解除锁定' }},
        {{ id: 'run', title: '自动修复与重启', sub: '校验回读并自动开机' }},
      ],
      repair_shared_data: [
        {{ id: 'home', title: '选择操作', sub: '修复旧版共享盘' }},
        {{ id: 'prep', title: '连线并检测', sub: '只读核验 0700 冲突' }},
        {{ id: 'run', title: '无损修复与重启', sub: '仅写 44 KiB GPT 并回读' }},
      ],
      upgrade_stage0: [
        {{ id: 'home', title: '选择操作', sub: '修复进不去安卓 Recovery' }},
        {{ id: 'prep', title: '连线并检测备份', sub: '只读备份当前双系统引导' }},
        {{ id: 'run', title: '无损升级与重启', sub: '仅写 96 MiB 引导并回读' }},
      ],
      restore_android: [
        {{ id: 'home', title: '选择操作', sub: '点卡片直接开始' }},
        {{ id: 'prep', title: '原厂备份', sub: '引导与分区表' }},
        {{ id: 'run',  title: '1 分钟还原', sub: '写回与逐字节校验' }},
      ],
    }};

    const app = {{
      mode: 'tablet_installer',
      cleanPreview: null,
      targetSlot: '',
      partitionNumbers: [],
      stepIdx: 0,
      preset: 'android-macos',
      skuGb: 512,
      env: null,
      state: null,
      mirrors: {{}},
      edl: {{ connected: false, details: '', lenovo_normal: false }},
      winDrvBusy: false,
      winDrvStickyError: false,
      coachActionKind: 'backup',
      firehoseCheck: null,
      oemResign: null,
      jobRunning: false,
      jobMode: 'run', // 'run' | 'inline_backup'
      jobDone: false,
      activeJobId: null,
      jobNextIdx: 0,
      jobPollTimer: null,
      lastOutDir: '',
      pendingAction: null,
      nativePickResolvers: {{}},
    }};

    window.__eldenNativeCallback = function(reqId, payload) {{
      const fn = app.nativePickResolvers[reqId];
      if (fn) {{ delete app.nativePickResolvers[reqId]; fn(payload); }}
    }};

    if (WIN_BRIDGE) {{
      WIN_BRIDGE.addEventListener('message', (ev) => {{
        const msg = ev.data;
        if (msg && msg.reqId && window.__eldenNativeCallback) {{
          window.__eldenNativeCallback(msg.reqId, msg.payload || {{}});
        }}
      }});
    }}

    function nativePickPath(kind) {{
      return new Promise((resolve) => {{
        const reqId = 'p_' + Math.random().toString(36).slice(2);
        app.nativePickResolvers[reqId] = resolve;
        if (NATIVE_BRIDGE) {{
          NATIVE_BRIDGE.postMessage({{ type: 'pickPath', reqId, kind }});
        }} else if (WIN_BRIDGE) {{
          WIN_BRIDGE.postMessage({{ type: 'pickPath', reqId, kind }});
        }}
      }});
    }}

    const $ = (id) => document.getElementById(id);
    const currentFlow = () => FLOWS[app.mode] || FLOWS.tablet_installer;

    async function apiGet(url) {{
      const resp = await fetch(url, {{ cache: 'no-store' }});
      if (!resp.ok) throw new Error(await resp.text());
      return resp.json();
    }}

    async function apiPost(url, payload) {{
      const resp = await fetch(url, {{
        method: 'POST',
        headers: {{ 'Content-Type': 'application/json', 'X-Elden-Token': TOKEN }},
        body: JSON.stringify(payload || {{}}),
      }});
      const data = await resp.json().catch(() => ({{ error: resp.statusText }}));
      if (!resp.ok) throw new Error(data.error || resp.statusText);
      return data;
    }}

    function renderSidebarStepper() {{
      const flow = currentFlow();
      const pct = Math.round(((app.stepIdx + 1) / flow.length) * 100);
      $('nav-frac').textContent = `第 ${{app.stepIdx + 1}} / ${{flow.length}} 步`;
      $('rail-bar-fill').style.width = `${{pct}}%`;
      $('rail-bar').setAttribute('aria-valuenow', String(pct));
      $('stepper-nav').innerHTML = flow.map((st, idx) => {{
        const stateCls = idx === app.stepIdx ? 'active' : (idx < app.stepIdx ? 'done' : 'pending');
        const num = idx < app.stepIdx ? '✓' : String(idx + 1);
        const ariaCur = idx === app.stepIdx ? ' aria-current="step"' : '';
        return `<li class="step-node ${{stateCls}}"${{ariaCur}}>
          <span class="step-num" aria-hidden="true">${{num}}</span>
          <div class="step-text"><div class="step-title">${{st.title}}</div><div class="step-sub">${{st.sub}}</div></div>
        </li>`;
      }}).join('');
    }}

    function goStepIndex(nextIdx) {{
      const flow = currentFlow();
      const clamped = Math.max(0, Math.min(flow.length - 1, nextIdx));
      const direction = clamped >= app.stepIdx ? 'forward' : 'back';
      app.stepIdx = clamped;

      const pageId = flow[clamped].id;
      ['home', 'prep', 'layout', 'run'].forEach((pid) => {{
        const sec = $(`page-${{pid}}`);
        sec.classList.remove('anim-forward', 'anim-back');
        if (pid === pageId) {{
          sec.classList.remove('hidden');
          // Force reflow so slide animation plays crisply every transition
          void sec.offsetWidth;
          sec.classList.add(direction === 'forward' ? 'anim-forward' : 'anim-back');
        }} else {{
          sec.classList.add('hidden');
        }}
      }});

      renderSidebarStepper();
      $('toolbar-title').textContent = `第 ${{clamped + 1}} / ${{flow.length}} 步 · ${{flow[clamped].title}}`;

      const isFirst = clamped === 0;
      const isLast = clamped === flow.length - 1;
      app.jobDone = false;
      $('btn-prev').classList.toggle('hidden', isFirst);
      $('btn-top-back').classList.toggle('hidden', isFirst);
      $('btn-next').classList.toggle('hidden', isFirst);
      $('btn-cancel-job').classList.add('hidden');
      if (isFirst) {{
        $('bottom-hint').textContent = '点选上方任意卡片直接进入下一步 · 随时可返回';
      }} else if (!isLast) {{
        const nextTitle = flow[clamped + 1].title;
        $('btn-next').textContent = `下一步：${{nextTitle}} →`;
        $('bottom-hint').textContent = '';
      }}

      if (pageId === 'prep') {{
        app.cleanPreview = null;
        app.targetSlot = '';
        app.partitionNumbers = [];
        if (app.mode === 'clean_slot') $('btn-next').textContent = '只读检测分区和引导 →';
        $('backup-inline-box').classList.add('hidden');
        if (app.mode === 'clean_gpt') $('btn-next').textContent = '只读备份并查看清理范围 →';
        if (app.mode === 'reset_boot_guard') $('btn-next').textContent = '一键自动检测并修复 →';
        if (app.mode === 'repair_shared_data') $('btn-next').textContent = '只读检测旧版共享盘 →';
        if (app.mode === 'upgrade_stage0') $('btn-next').textContent = '只读检测并备份当前引导 →';
        refreshPrepVisibility();
        updateCoachBanners();
      }}
      if (pageId === 'layout') {{ refreshPresetSliders(); updateCoachBanners(); }}
      if (pageId === 'run') {{
        $('job-panel').classList.add('hidden');
        renderReview();
        updateRunGate();
      }}
      document.querySelector('.scroll-body').scrollTo({{ top: 0, behavior: 'smooth' }});
    }}

    function refreshPrepVisibility() {{
      const isUpd = app.mode === 'update_macos';
      const isRes = app.mode === 'restore_android';
      const isDirect9008 = isDirect9008Tool();
      $('boot-guard-guide').classList.toggle('hidden', app.mode !== 'reset_boot_guard');
      $('shared-data-guide').classList.toggle('hidden', app.mode !== 'repair_shared_data');
      $('stage0-upgrade-guide').classList.toggle('hidden', app.mode !== 'upgrade_stage0');
      $('sec-firehose').classList.toggle('hidden', isUpd);
      $('sec-backups').classList.toggle('hidden', isUpd || isDirect9008);
      $('backup-row').classList.toggle('hidden', isDirect9008);
      $('sec-update-inputs').classList.toggle('hidden', !isUpd);
      const showTables = !isUpd && (!isRes || $('chk-restore-gpt').checked);
      $('fld-gpt0').classList.toggle('hidden', !showTables);
      $('fld-gpt0-bak').classList.toggle('hidden', !showTables);
      $('inline-restore-opt').classList.toggle('hidden', !isRes);
      $('fld-gpt4').classList.toggle('hidden', isUpd);

      const heads = {{
        tablet_installer: ['连接平板，准备好原厂引导备份', '公开 AOSP 绿锁密钥已内置免下载；没有备份可直接一键只读备份。'],
        pc_install: ['连接平板，准备好原厂引导与分区表', '选好原厂备份后会自动识别 256G / 512G / 1TB 容量和绿锁状态。'],
        update_macos: ['确认上次缓存与推送方式', '1 分钟增量重拼新版 BOOT.BIN，保留全部文件，异常自动回滚。'],
        restore_android: ['选好原厂备份，准备还原安卓', '写回原厂引导与分区表后会自动逐字节回读校验，确保完好无损。'],
        clean_slot: ['清理系统分区与引导', '连接 9008 后，先备份分区表和两槽引导，再选择要移除的分区表项或备用引导。'],
        clean_gpt: ['清理脏分区表', '先读取本机主表和尾表，检查原厂保护区。下一步确认清空数据后才会写入。'],
        reset_boot_guard: ['进不去 macOS / 提示 Not Found？一键修复', '无需备份文件、不碰系统与个人数据，连上 9008 点一下就会自动检测、无损解除锁定并重启。'],
        repair_shared_data: ['修复旧版 0700 共享盘（解决切安卓 CrashDump）', '只读备份本机主尾表并仅修正 shared_data 的 16 字节类型 GUID，保留双系统与全部数据。'],
        upgrade_stage0: ['修复进不去安卓 Recovery（无损升级双系统引导）', '自动备份并保留原安卓内核，整套换入最新正式版双系统引导，仅写单个引导分区且不丢数据。'],
      }};
      $('prep-title').textContent = heads[app.mode][0];
      $('prep-desc').textContent = heads[app.mode][1];
    }}

    function checkFirehose(delay = 0) {{
      const input = $('inp-firehose');
      const status = $('firehose-status');
      const path = input.value.trim();
      clearTimeout(app.firehoseCheck?.timer);
      const check = {{ path, ok: null }};
      app.firehoseCheck = check;
      input.removeAttribute('aria-invalid');
      status.className = path ? 'hint' : 'hint hidden';
      status.textContent = path ? '正在核验 9008 引导文件…' : '';
      updateCoachBanners();
      if (!path) return;
      check.timer = setTimeout(async () => {{
        let report;
        try {{
          const res = await apiPost('/api/inspect', {{ firehose_path: path }});
          report = res.firehose;
        }} catch (err) {{
          report = {{ ok: false, error: err.message }};
        }}
        if (app.firehoseCheck !== check) return;
        check.ok = Boolean(report?.ok);
        input.setAttribute('aria-invalid', String(!check.ok));
        status.className = check.ok ? 'hint' : 'callout danger';
        status.textContent = check.ok
          ? (report.pinned ? '✓ 与已核验的 Y700 四代 Firehose 文件一致' : '✓ 已识别 Firehose 引导文件')
          : (report?.error || '无法核验 9008 引导文件，请重新选取。');
        updateCoachBanners();
      }}, delay);
    }}

    function firehoseReady(path) {{
      return app.firehoseCheck?.ok && app.firehoseCheck.path === path;
    }}

    function updateCoachBanners() {{
      // Update 9008 live radar in Step 2
      const rPrep = $('edl-radar-prep');
      const rPrepTxt = $('edl-radar-prep-text');
      const fhVal = $('inp-firehose').value.trim();
      if (app.edl.connected) {{
        rPrep.classList.toggle('connected', !app.edl.needs_winusb);
        if (app.edl.needs_winusb) {{
          const isMissing = Boolean(app.edl.driver_missing);
          const svc = app.edl.driver_service || '传统 COM 串口驱动';
          const actLabel = isMissing ? '一键安装 9008 驱动' : '一键切换 WinUSB 驱动';
          rPrepTxt.innerHTML = isMissing
            ? `<strong>⚠️ 已检测到 9008 平板（${{escapeHtml(app.edl.details || 'QUSB_BULK')}}），但尚未安装 WinUSB 驱动！</strong>点上方「${{actLabel}}」（约 2 秒完成，免 Zadig、无需拔线），亮绿灯后即可备份与刷入。`
            : `<strong>⚠️ 检测到 9008 平板（${{escapeHtml(app.edl.details || '05c6:9008')}}），当前挂在传统串口驱动（${{escapeHtml(svc)}}）！</strong>点上方「${{actLabel}}」即可自动切换（免 Zadig、免拔线、不删原驱动）。`;
          if (!app.winDrvBusy && !app.winDrvStickyError) {{
            const drvBox = $('win-driver-box');
            const drvTitle = $('win-driver-title');
            const drvMsg = $('win-driver-msg');
            const drvBtn = $('btn-install-win-drv');
            if (drvBox && drvMsg) {{
              drvBox.className = 'callout warn';
              if (drvTitle) drvTitle.textContent = isMissing ? '已检测到 9008 平板，但缺少 WinUSB 驱动（免 Zadig）' : '检测到 9008 平板当前使用传统 COM 串口驱动';
              drvMsg.textContent = isMissing
                ? 'Windows 当前将该平板识别为未装驱动的 QUSB_BULK 设备，点右侧按钮约 2 秒自动安装微软 WHQL 签名 WinUSB 驱动并立即绑定（无需拔线）。'
                : `检测到 9008 平板当前使用传统串口驱动（${{svc}}，常见于刷机匣/QFIL），点右侧按钮即可一键自动切换为高通官方 WinUSB 驱动（不删原驱动、无需手动打开设备管理器或 Zadig）。`;
              if (drvBtn) drvBtn.textContent = actLabel;
            }}
          }}
        }} else {{
          app.winDrvStickyError = false;
          rPrepTxt.innerHTML = `<strong>✓ 已检测到平板（${{escapeHtml(app.edl.details || '高通 9008')}}）</strong>`;
        }}
      }} else if (app.edl.lenovo_normal) {{
        rPrep.classList.remove('connected');
        rPrepTxt.innerHTML = '<strong>检测到联想平板当前处于开机/普通模式，尚未进 9008！</strong>请先长按「电源 + 音量减」10 秒彻底关机，再只按住「音量加」重插线。';
      }} else {{
        rPrep.classList.remove('connected');
        rPrepTxt.innerHTML = '<strong>正在实时监听高通 9008…</strong> 请按下方 3 步让平板进入 9008（未连上时自动锁定备份与刷机按钮）。';
      }}

      // Hard-gate One-Click 9008 Backup button: require live 9008 + WinUSB driver + Firehose path!
      const bakBtn = $('btn-backup-run');
      const edlReady = Boolean(app.edl.connected && !app.edl.needs_winusb);
      const loaderReady = firehoseReady(fhVal);
      const loaderRejected = fhVal && app.firehoseCheck?.ok === false;
      const canBackup = edlReady && loaderReady;
      bakBtn.disabled = !canBackup || app.jobRunning;
      bakBtn.textContent = !loaderReady
        ? (loaderRejected ? '请重新选择引导文件' : (fhVal ? '正在核验引导文件…' : '请先选引导文件'))
        : (!app.edl.connected
            ? '等待连上 9008…'
            : (app.edl.needs_winusb
                ? (app.edl.driver_missing ? '请先安装 9008 驱动' : '请先切换 WinUSB 驱动')
                : '一键只读备份'));

      // Prep coach banner & Next button hard gate
      const bar = $('coach-prep');
      const dot = $('coach-prep-dot');
      const txt = $('coach-prep-text');
      const actBtn = $('btn-coach-action');
      actBtn.classList.add('hidden');
      actBtn.disabled = true;
      app.coachActionKind = 'backup';
      let stepReady = false;
      let nextBlockReason = '';

      const curPage = currentFlow()[app.stepIdx]?.id;

      if (app.mode === 'update_macos') {{
        const fw = $('inp-upd-fw').value.trim();
        const disk = $('inp-upd-disk').value.trim();
        const inv = $('inp-upd-inv').value.trim();
        if (!fw) {{ txt.textContent = '第 1 步：请先选取本机 10 个专有固件目录。'; dot.textContent = '1'; nextBlockReason = '请先选取固件目录'; }}
        else if (!disk) {{ txt.textContent = '第 2 步：请选取上次组装缓存的 disk.img。'; dot.textContent = '2'; nextBlockReason = '请先选取 disk.img'; }}
        else if (!inv) {{ txt.textContent = '第 3 步：请选取对应的 root-inventory.json。'; dot.textContent = '3'; nextBlockReason = '请先选取 root-inventory.json'; }}
        else {{ stepReady = true; txt.textContent = '全部缓存已就绪！点击右下角按钮即可进入最后一步推送升级。'; dot.textContent = '✓'; }}
      }} else {{
        const boot = $('inp-stock-boot').value.trim();
        const gpt0 = $('inp-gpt0').value.trim();
        const unlocked = $('chk-unlocked-bl').checked;
        const unlockedFastbootOnly = app.mode === 'tablet_installer' && unlocked && !fhVal;
        const needGpt = app.mode === 'pc_install' || (app.mode === 'restore_android' && $('chk-restore-gpt').checked);
        const need9008Now = (app.mode === 'tablet_installer' && !unlockedFastbootOnly) || app.mode === 'restore_android';

        if (fhVal && !loaderReady) {{
          nextBlockReason = loaderRejected ? '请重新选择 9008 引导文件' : '正在核验 9008 引导文件…';
          txt.textContent = nextBlockReason;
          dot.textContent = '!';
        }} else if (app.edl.connected && app.edl.needs_winusb && !unlockedFastbootOnly) {{
          const isMissing = Boolean(app.edl.driver_missing);
          txt.textContent = isMissing
            ? '已检测到 9008 平板，但缺少 WinUSB 驱动！请先点右侧「立即安装 9008 驱动」（约 2 秒完成，免 Zadig）。'
            : '已检测到 9008 平板，但当前挂在传统串口驱动！请先点右侧「一键切换 WinUSB 驱动」（免拔线、不删原驱动）。';
          dot.textContent = '!';
          app.coachActionKind = 'install_drv';
          actBtn.textContent = isMissing ? '立即安装 9008 驱动' : '一键切换 WinUSB 驱动';
          actBtn.disabled = app.winDrvBusy;
          actBtn.classList.remove('hidden');
          nextBlockReason = isMissing ? '请先一键安装 9008 WinUSB 驱动' : '请先一键切换 WinUSB 驱动';
        }} else if (!fhVal && (!unlocked || app.mode === 'restore_android' || isDirect9008Tool())) {{
          txt.textContent = '当前只需做这一步：选取 prog_firehose_ddr.elf 高通引导文件（或点下方从线刷包目录导入）。';
          dot.textContent = '1';
          nextBlockReason = '请先选取高通引导文件';
        }} else if (isDirect9008Tool()) {{
          stepReady = canBackup;
          nextBlockReason = app.mode === 'reset_boot_guard'
            ? '第 2 步：平板彻底关机后只按住「音量加」插长边口连电脑（亮绿灯后自动解锁）'
            : (app.mode === 'repair_shared_data'
                ? '第 2 步：平板彻底关机后只按住「音量加」插长边口连电脑（亮绿灯后自动解锁检测）'
                : (app.mode === 'upgrade_stage0'
                    ? '第 2 步：平板彻底关机后只按住「音量加」插长边口连电脑（亮绿灯后自动检测并备份当前引导）'
                    : '等待平板进入 9008 模式…'));
          txt.textContent = canBackup
            ? (app.mode === 'reset_boot_guard'
                ? '✓ 平板已连上！点右下角「一键自动检测并修复」，约 5 秒全自动完成且不丢数据。'
                : (app.mode === 'repair_shared_data'
                    ? '✓ 平板已连上！点右下角「只读检测旧版共享盘」，核对无误后仅写 44 KiB GPT 无损修复。'
                    : (app.mode === 'upgrade_stage0'
                        ? '✓ 平板已连上！点右下角「只读检测并备份当前引导」，核对无误后 10 秒无损升级双系统引导。'
                        : '已连接。点击下方按钮读取本机分区表。')))
            : nextBlockReason;
          dot.textContent = canBackup ? '✓' : '2';
        }} else if (unlockedFastbootOnly) {{
          stepReady = true;
          txt.textContent = '✓ 已勾选「已解锁 BL」且未选 9008 引导：下一步将制备安装器镜像（需自行 Fastboot 启动）；如需一键 6 秒直刷，请先在上方选好 prog_firehose_ddr.elf 并连接 9008。';
          dot.textContent = '✓';
        }} else if (!boot || (needGpt && !gpt0)) {{
          if (canBackup && !app.jobRunning) {{
            txt.textContent = '✓ 已连上 9008 平板！点右侧「立即一键备份」自动备份并填齐全部文件。';
            dot.textContent = '✓';
            actBtn.textContent = '立即一键备份';
            actBtn.disabled = false;
            actBtn.classList.remove('hidden');
            nextBlockReason = '请先一键备份或选取原厂备份文件';
          }} else if (app.jobRunning && app.jobMode === 'inline_backup') {{
            txt.textContent = '正在只读备份原厂引导与分区表，完成后平板仍保持在 9008…';
            dot.textContent = '…';
            nextBlockReason = '正在执行只读备份…';
          }} else {{
            txt.textContent = '请先让平板进入 9008 一键备份（或点下方「从线刷包目录导入…」/ 选取已有原厂备份）。';
            dot.textContent = '2';
            nextBlockReason = '请先备齐原厂 boot 备份';
          }}
        }} else if (need9008Now && !edlReady) {{
          txt.textContent = '原厂备份已就绪！现在按下方 3 步让平板进入 9008（亮绿灯后自动解锁「下一步」）。';
          dot.textContent = '3';
          nextBlockReason = '等待平板进入 9008 模式…';
        }} else if (!unlocked && app.oemResign && app.oemResign.needed && app.mode === 'pc_install') {{
          stepReady = false;
          txt.textContent = '检测到 ZUXOS .259 / .358 联想正式签名：绿锁模式暂不支持电脑端离线全量组装，请点右侧「一键切换到平板 3K 触控安装器」（自动免降级完成）。';
          dot.textContent = '!';
          app.coachActionKind = 'switch_tablet_installer';
          actBtn.textContent = '一键切换到平板 3K 触控安装器';
          actBtn.disabled = false;
          actBtn.classList.remove('hidden');
          nextBlockReason = '绿锁 .259/.358 请改用平板 3K 触控安装器';
        }} else if (!unlocked && app.oemResign && app.oemResign.needed && !app.oemResign.abl_ok) {{
          const ablVal = $('inp-testkey-abl') ? $('inp-testkey-abl').value.trim() : '';
          const ablLower = ablVal.toLowerCase();
          const pickedFirehose = Boolean(
            ablVal && ((fhVal && ablVal === fhVal) || ablLower.includes('firehose') || ablLower.includes('devprg'))
          );
          stepReady = false;
          dot.textContent = '!';
          txt.textContent = pickedFirehose
            ? '选重了 9008 引导文件（prog_firehose_ddr.elf）！请在下方改选旧版 .073/.096/.138 的约 1 MB 绿锁 abl.elf / abl.img。'
            : (app.oemResign.abl_msg
                ? ('免降级签名链未就绪：' + app.oemResign.abl_msg)
                : '检测到 ZUXOS .259 / .358 联想签名：请先在下方选取旧版 1 MB 绿锁 abl.elf（核验通过后自动亮绿灯）。');
          nextBlockReason = pickedFirehose ? '请改选旧版 1 MB abl.elf（勿选 Firehose）' : '请先选取并核验旧版 1 MB 绿锁 abl.elf';
        }} else {{
          stepReady = true;
          txt.textContent = unlocked
            ? '✓ 已解锁 BL + 9008 与原厂备份均已就绪！点右下角蓝色按钮进入最后一步6 秒直刷。'
            : '✓ 9008 连接与原厂备份已全部就绪！点右下角蓝色按钮进入最后一步。';
          dot.textContent = '✓';
        }}
      }}
      bar.classList.toggle('ready', stepReady);

      // Layout step (pc_install) hard gate
      if (curPage === 'layout' && app.mode === 'pc_install') {{
        const fwDir = $('inp-fw-dir').value.trim();
        const lBar = $('coach-layout');
        const lDot = $('coach-layout-dot');
        const lTxt = $('coach-layout-text');
        if (!fwDir) {{
          stepReady = false;
          nextBlockReason = '请先选取本机 10 个专有固件目录';
          lBar.classList.remove('ready');
          lDot.textContent = '!';
          lTxt.textContent = '调好比例后，请选取下方本机提取的 10 个专有固件目录。';
        }} else {{
          stepReady = true;
          nextBlockReason = '';
          lBar.classList.add('ready');
          lDot.textContent = '✓';
          lTxt.textContent = '空间比例与固件目录均已就绪！点右下角进入最后一步打包与刷入。';
        }}
      }}

      if (curPage === 'prep' || curPage === 'layout') {{
        const inInlineBackup = app.jobRunning && app.jobMode === 'inline_backup';
        $('btn-cancel-job').classList.toggle('hidden', !inInlineBackup);
        $('btn-next').classList.remove('hidden');
        $('btn-next').disabled = !stepReady || app.jobRunning;
        $('btn-next').classList.toggle('ready-pulse', stepReady && !app.jobRunning);
        $('bottom-hint').textContent = inInlineBackup
          ? '正在只读备份原厂分区表与引导，请勿拔线…'
          : (stepReady ? '✓ 条件已全部满足，可以进入下一步' : nextBlockReason);
      }}

      updateRunGate();
    }}

    function updateRunGate() {{
      const curPage = currentFlow()[app.stepIdx]?.id;
      if (curPage !== 'run') return;
      const unlocked = $('chk-unlocked-bl').checked;
      const fhVal = $('inp-firehose').value.trim();
      const unlockedFastbootOnly = app.mode === 'tablet_installer' && unlocked && !fhVal;
      const need9008 = (app.mode === 'tablet_installer' && !unlockedFastbootOnly)
        || app.mode === 'restore_android' || isDirect9008Tool();
      const radar = $('edl-radar-run');
      const rTxt = $('edl-radar-run-text');
      const btn = $('btn-next');
      const hint = $('bottom-hint');

      // While a job is actively running or just succeeded (tablet rebooting!), freeze 9008 warning radar
      if (app.jobRunning) {{
        if (app.mode === 'clean_slot') $('slot-picker').querySelectorAll('input,button').forEach(el => el.disabled = true);
        radar.classList.add('hidden');
        btn.classList.add('hidden');
        $('btn-cancel-job').classList.remove('hidden');
        hint.textContent = '正在执行任务，请保持数据线直连切勿拔线…';
        return;
      }}
      if (app.jobDone) {{
        radar.classList.add('hidden');
        $('btn-cancel-job').classList.add('hidden');
        btn.classList.remove('hidden');
        btn.disabled = false;
        btn.textContent = '完成并返回首页';
        btn.classList.remove('ready-pulse');
        hint.textContent = '✓ 任务已顺利完成';
        return;
      }}

      $('btn-cancel-job').classList.add('hidden');
      btn.classList.remove('hidden');
      const btnRealText = {{
        tablet_installer: unlockedFastbootOnly ? '制备安装器镜像（手动 Fastboot）' : '开始 6 秒刷入触控安装器',
        pc_install: '开始打包并刷入平板',
        update_macos: '开始 1 分钟无损升级',
        restore_android: '开始还原原厂安卓',
        clean_slot: '核对清理范围…',
        clean_gpt: '清理脏分区表',
        reset_boot_guard: '一键重置启动保护并重启',
        repair_shared_data: '一键无损修复旧版共享盘并重启',
        upgrade_stage0: '一键无损升级双系统引导并重启',
      }};

      radar.classList.toggle('hidden', !need9008);
      if (app.mode === 'clean_slot' && !app.targetSlot && !app.partitionNumbers.length) {{
        btn.disabled = true;
        btn.classList.remove('ready-pulse');
        btn.textContent = '请选择清理项';
        const scan = app.cleanPreview?.slot_scan;
        const available = scan ? [...scan.slots, ...scan.extras].some(item => !item.blocked) : false;
        hint.textContent = !scan ? '请先返回上一步完成只读检测' : (available ? '请选择分区表项或引导' : '没有可清理的分区或引导');
        return;
      }}
      if (app.mode !== 'update_macos' && (need9008 || fhVal) && !firehoseReady(fhVal)) {{
        btn.disabled = true;
        btn.classList.remove('ready-pulse');
        hint.textContent = '请返回第 2 步核验 9008 引导文件';
        return;
      }}
      if (!need9008) {{
        btn.disabled = false;
        btn.textContent = btnRealText[app.mode] || '开始正式执行';
        btn.classList.add('ready-pulse');
        hint.textContent = unlockedFastbootOnly
          ? '未选 9008 引导，本次制备镜像不写机（返回选引导即可一键直刷）'
          : '✓ 已就绪，点击右下角开始执行';
        return;
      }}

      if (app.edl.connected) {{
        radar.classList.toggle('connected', !app.edl.needs_winusb);
        const runDrvBtn = $('btn-install-win-drv-run');
        if (runDrvBtn) {{
          runDrvBtn.classList.toggle('hidden', !app.edl.needs_winusb);
          runDrvBtn.textContent = app.edl.driver_missing ? '一键安装 9008 驱动' : '一键切换 WinUSB 驱动';
        }}
        if (app.edl.needs_winusb) {{
          const isMissing = Boolean(app.edl.driver_missing);
          const svc = app.edl.driver_service || '传统 COM 串口驱动';
          if (!app.winDrvBusy && !app.winDrvStickyError) {{
            rTxt.innerHTML = isMissing
              ? `<strong>⚠️ 平板 9008（${{escapeHtml(app.edl.details || 'QUSB_BULK')}}）尚未安装 WinUSB 驱动，请点右侧「一键安装 9008 驱动」</strong>（单次授权约 2 秒完成，免 Zadig、无需拔线）。`
              : `<strong>⚠️ 平板 9008 当前挂在传统串口驱动（${{escapeHtml(svc)}}），请点右侧「一键切换 WinUSB 驱动」</strong>（单次授权自动切换，免 Zadig、不删原驱动，切完即可 6 秒刷入）。`;
          }}
        }} else {{
          rTxt.innerHTML = `<strong>✓ 平板 9008 已连接（${{escapeHtml(app.edl.details || '05c6:9008')}}）</strong>，现在可以安全开始刷写。`;
        }}
        btn.disabled = Boolean(app.edl.needs_winusb);
        btn.textContent = app.edl.needs_winusb
          ? (app.edl.driver_missing ? '请先点上方安装 9008 驱动…' : '请先点上方切换 WinUSB 驱动…')
          : (btnRealText[app.mode] || '开始正式执行');
        btn.classList.toggle('ready-pulse', !app.edl.needs_winusb);
        hint.textContent = app.edl.needs_winusb
          ? (app.edl.driver_missing ? '⚠️ 请先点上方「一键安装 9008 驱动」，亮绿灯后自动解锁刷入' : '⚠️ 请先点上方「一键切换 WinUSB 驱动」，切换成功后自动解锁刷入')
          : '✓ 9008 已就绪，点击右下角开始写入';
      }} else {{
        const runDrvBtn = $('btn-install-win-drv-run');
        if (runDrvBtn) runDrvBtn.classList.add('hidden');
        radar.classList.remove('connected');
        rTxt.innerHTML = app.edl.lenovo_normal
          ? '<strong>检测到平板当前在开机/普通模式，未进 9008！</strong>请长按「电源 + 音量减」10 秒彻底关机，再只按住「音量加」重插线。'
          : '<strong>等待平板连接高通 9008 模式…</strong> 关机后按住「音量加」直连 USB，检测到 9008 后自动解锁右下角刷入按钮。';
        btn.disabled = true;
        btn.textContent = '等待平板连接 9008…';
        btn.classList.remove('ready-pulse');
        hint.textContent = '请先让平板进入 9008 模式';
      }}
    }}

    async function refreshPresetSliders() {{
      const isSingle = app.preset === 'macos-only';
      const hasLinux = app.preset === 'android-linux-macos';
      $('sec-sliders').classList.toggle('hidden', isSingle);
      $('slider-linux-wrap').classList.toggle('hidden', !hasLinux);
      $('lbl-linux-rootfs').classList.toggle('hidden', !hasLinux);
      if (!isSingle) await updateLayoutPreview();
    }}

    async function updateLayoutPreview() {{
      const sku = parseInt($('sel-sku').value, 10) || 512;
      const andGib = parseInt($('rng-android').value, 10) || 128;
      const linGib = app.preset === 'android-linux-macos' ? (parseInt($('rng-linux').value, 10) || 96) : 0;
      const shGib = parseInt($('rng-shared').value, 10) || 0;
      const preview = await apiPost('/api/layout-preview', {{
        sku_gb: sku, preset: app.preset, android_gib: andGib, linux_gib: linGib, shared_gib: shGib,
      }});
      $('rng-android').max = preview.limits.android_max;
      $('rng-android').value = preview.android_gib;
      $('val-android').textContent = `${{preview.android_gib}} GiB (${{preview.pct.android}}%)`;

      if (app.preset === 'android-linux-macos') {{
        $('rng-linux').max = preview.limits.linux_max;
        $('rng-linux').value = preview.linux_gib;
        $('val-linux').textContent = `${{preview.linux_gib}} GiB (${{preview.pct.linux}}%)`;
      }}

      $('rng-shared').max = preview.limits.shared_max;
      $('rng-shared').value = preview.shared_gib;
      $('val-shared').textContent = preview.shared_gib > 0 ? `${{preview.shared_gib}} GiB (${{preview.pct.shared}}%)` : '不划分';

      const segs = [];
      const legs = [];
      const addSeg = (cls, label, gib, pct, color) => {{
        if (gib <= 0) return;
        segs.push(`<div class="storage-seg ${{cls}}" style="width:${{Math.max(pct, 4)}}%">${{pct >= 11 ? `${{label}} ${{gib}}G` : ''}}</div>`);
        legs.push(`<span class="legend-item"><span class="swatch" style="background:${{color}}"></span>${{label}} <b>${{gib}} GiB</b> (${{pct}}%)</span>`);
      }};
      addSeg('seg-android', 'Android', preview.android_gib, preview.pct.android, '#34c759');
      addSeg('seg-linux', 'Linux', preview.linux_gib, preview.pct.linux, '#af52de');
      addSeg('seg-shared', '共享盘', preview.shared_gib, preview.pct.shared, '#ff9500');
      addSeg('seg-macos', 'macOS', preview.macos_gib, preview.pct.macos, '#007aff');
      $('storage-bar').innerHTML = segs.join('');
      $('storage-legend').innerHTML = legs.join('');
    }}

    function applyRatioPreset(kind) {{
      document.querySelectorAll('[data-ratio]').forEach((b) => b.classList.toggle('active', b.dataset.ratio === kind));
      const sku = parseInt($('sel-sku').value, 10) || 512;
      const usable = sku >= 900 ? 926 : (sku >= 512 ? 448 : 210);
      const hasLinux = app.preset === 'android-linux-macos';
      if (kind === 'balanced') {{
        $('rng-android').value = Math.round((usable * (hasLinux ? 0.28 : 0.32)) / 8) * 8;
        if (hasLinux) $('rng-linux').value = Math.round((usable * 0.22) / 8) * 8;
      }} else if (kind === 'macos_big') {{
        $('rng-android').value = Math.max(32, Math.round((usable * 0.16) / 8) * 8);
        if (hasLinux) $('rng-linux').value = Math.max(48, Math.round((usable * 0.14) / 8) * 8);
      }} else if (kind === 'android_big') {{
        $('rng-android').value = Math.round((usable * (hasLinux ? 0.45 : 0.56)) / 8) * 8;
        if (hasLinux) $('rng-linux').value = Math.max(48, Math.round((usable * 0.16) / 8) * 8);
      }}
      updateLayoutPreview();
    }}

    function isCleanup() {{
      return app.mode === 'clean_gpt' || app.mode === 'clean_slot';
    }}

    function isDirect9008Tool() {{
      return isCleanup() || app.mode === 'reset_boot_guard' || app.mode === 'repair_shared_data' || app.mode === 'upgrade_stage0';
    }}

    function collectConfig() {{
      if (app.mode === 'clean_slot') {{
        return {{ mode: app.mode, firehose_path: $('inp-firehose').value.trim(),
          preview_id: app.cleanPreview?.job_id, target_slot: app.targetSlot, partition_numbers: app.partitionNumbers }};
      }}
      if (app.mode === 'clean_gpt' || app.mode === 'reset_boot_guard' || app.mode === 'repair_shared_data' || app.mode === 'upgrade_stage0') {{
        return {{ mode: app.mode, firehose_path: $('inp-firehose').value.trim(), preview_id: app.cleanPreview?.job_id }};
      }}
      return {{
        mode: app.mode,
        slot: $('sel-slot').value,
        unlocked_bl: $('chk-unlocked-bl').checked,
        firehose_path: $('inp-firehose').value.trim(),
        stock_boot: $('inp-stock-boot').value.trim(),
        gpt_main0: $('inp-gpt0').value.trim(),
        gpt_backup0: $('inp-gpt0-bak').value.trim(),
        gpt_main4: $('inp-gpt4').value.trim(),
        testkey_abl: $('inp-testkey-abl') ? $('inp-testkey-abl').value.trim() : '',
        stock_vbmeta: $('inp-stock-vbmeta') ? $('inp-stock-vbmeta').value.trim() : '',
        preset: app.preset,
        sku_gb: parseInt($('sel-sku').value, 10) || 512,
        android_gib: parseInt($('rng-android').value, 10) || 128,
        linux_gib: app.preset === 'android-linux-macos' ? (parseInt($('rng-linux').value, 10) || 96) : 0,
        shared_gib: parseInt($('rng-shared').value, 10) || 0,
        include_linux_rootfs: $('chk-linux-rootfs').checked,
        fw_dir: (app.mode === 'update_macos' ? $('inp-upd-fw').value : $('inp-fw-dir').value).trim(),
        sensors_pack: $('inp-sensors').value.trim(),
        ram_gb: $('sel-ram').value,
        mac_user: $('inp-mac-user').value.trim() || 'y700',
        mac_pass: $('inp-mac-pass').value.trim() || '123456',
        disk_img: $('inp-upd-disk').value.trim(),
        root_inventory: $('inp-upd-inv').value.trim(),
        ota_channel: $('sel-ota-channel').value,
        ssh_host: $('inp-ssh-host').value.trim() || 'erhai@Lenovo-Legion-Y700-Gen-4.local',
        ota_reboot: $('chk-ota-reboot').checked,
        restore_gpt: $('chk-restore-gpt').checked,
      }};
    }}

    function escapeHtml(s) {{
      return String(s).replace(/[&<>"']/g, (c) => ({{ '&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;' }}[c]));
    }}

    function slotScope() {{
      const extras = app.cleanPreview?.slot_scan?.extras || [];
      const selected = extras.filter(p => app.partitionNumbers.includes(p.number));
      const boot = app.targetSlot ? '将 ' + app.targetSlot.toUpperCase() + ' 槽标为不可启动并清空引导' : '保留 A、B 槽引导';
      if (!selected.length) return app.targetSlot ? '仅' + boot : '请选择分区表项或引导';
      const names = selected.map(p => p.name + '（' + p.size + '）').join('、');
      return '移除 ' + names + ' 分区表项，' + boot;
    }}

    function renderSlotPicker() {{
      const scan = app.cleanPreview?.slot_scan;
      if (!scan) {{
        $('slot-options').innerHTML = '';
        $('slot-partitions').innerHTML = '<p class="hint">尚未读取本机分区表与引导，请返回上一步检测。</p>';
        return;
      }}
      $('slot-options').innerHTML = scan.slots.map(item => {{
        const status = item.unbootable ? '已标记不可启动' : (item.successful ? '有启动成功记录' : '无启动成功记录');
        const selected = item.slot === app.targetSlot;
        const badge = item.slot === scan.current ? ' · 当前' : '';
        return '<button type="button" class="choice-card' + (selected ? ' selected' : '') +
          '" data-slot="' + item.slot + '" aria-pressed="' + selected + '"' + (item.blocked ? ' disabled' : '') +
          '><h3>' + item.slot.toUpperCase() + ' 槽' + badge + '</h3><p>' +
          escapeHtml(item.label + ' · ' + status) + '</p><p>' +
          escapeHtml(item.blocked || (selected ? '已选清空引导' : '点击清空引导')) + '</p></button>';
      }}).join('');
      $('slot-partitions').innerHTML = scan.extras.map(part => {{
        const name = escapeHtml(part.name + ' · ' + part.size);
        if (part.blocked) return '<p class="hint">' + name + ' · ' + escapeHtml(part.blocked) + '，保留</p>';
        const label = part.label ? ' · ' + escapeHtml(part.label) : '';
        return '<label class="check-label"><input type="checkbox" value="' + part.number + '"' +
          (app.partitionNumbers.includes(part.number) ? ' checked' : '') +
          '><span>' + name + label + '</span></label>';
      }}).join('') || '<p class="hint">没有额外分区</p>';
    }}

    $('slot-options').addEventListener('click', (event) => {{
      const btn = event.target.closest('button[data-slot]');
      if (!btn || btn.disabled || app.jobRunning || app.jobDone) return;
      app.targetSlot = app.targetSlot === btn.dataset.slot ? '' : btn.dataset.slot;
      renderReview();
      updateRunGate();
    }});
    $('slot-partitions').addEventListener('change', () => {{
      app.partitionNumbers = Array.from($('slot-partitions').querySelectorAll('input:checked'), el => Number(el.value));
      renderReview();
      updateRunGate();
    }});

    function renderReview() {{
      const cfg = collectConfig();
      const unlockedFastbootOnly = cfg.mode === 'tablet_installer' && cfg.unlocked_bl && !cfg.firehose_path;
      const titles = {{
        tablet_installer: unlockedFastbootOnly
          ? ['制备触控安装器镜像（手动 Fastboot 模式）', '未选 9008 引导文件，本次生成并校验带 AVB 页脚的镜像，不会自动向平板写机；如需一键 6 秒直刷请返回上一步选取 prog_firehose_ddr.elf。']
          : ['准备就绪 · 6 秒送入触控安装器', '只写 1 个引导分区，绝不触碰原厂底层保护区。'],
        pc_install: ['准备就绪 · 电脑端打包并直刷', '将按你设定的空间比例组装全部镜像并通过安全体检。'],
        update_macos: ['准备就绪 · 1 分钟无损升级 macOS', '旧版会自动留存，启动异常自动回滚。'],
        restore_android: ['准备就绪 · 1 分钟还原原厂安卓', '写回后自动逐字节回读核对 SHA-256。'],
        clean_slot: ['选择要移除的分区表项或备用引导', '移除分区表项仅释放为未分配空闲区（不会自动扩容安卓或 macOS，需重新分区或新建分区后方可使用）。安卓数据区与现役 macOS 套件受保护。'],
        clean_gpt: ['恢复原厂 16 分区布局', app.cleanPreview?.summary || '请先返回上一步读取本机分区表。'],
        reset_boot_guard: [
          app.jobDone ? '修复完成 · 平板正在自动重启' : '正在一键修复 macOS 启动保护',
          app.cleanPreview?.summary || '请先返回上一步连接 9008 并开始自动修复。',
        ],
        repair_shared_data: [
          app.jobDone ? '旧版共享盘修复完成 · 平板正在自动重启' : '确认无损修复旧版 0700 共享盘',
          app.cleanPreview?.summary || '请先返回上一步连接 9008 完成只读检测。',
        ],
        upgrade_stage0: [
          app.jobDone ? '双系统引导升级完成 · 平板正在自动重启' : '确认无损升级双系统引导（修复安卓 Recovery）',
          app.cleanPreview?.summary || '请先返回上一步连接 9008 完成只读检测与备份。',
        ],
      }};
      $('run-title').textContent = titles[cfg.mode][0];
      $('run-desc').textContent = titles[cfg.mode][1];
      if (cfg.mode === 'clean_slot' && app.jobDone) {{
        $('run-title').textContent = '清理完成';
        $('run-desc').textContent = '双槽引导及原始分区表已保存在电脑上。';
      }}
      const nextPreview = $('tablet-next-preview');
      nextPreview.classList.toggle('hidden', cfg.mode !== 'tablet_installer');
      $('boot-guard-next-guide').classList.toggle('hidden', !(cfg.mode === 'reset_boot_guard' && app.jobDone));
      $('shared-data-next-guide').classList.toggle('hidden', !(cfg.mode === 'repair_shared_data' && app.jobDone));
      $('stage0-upgrade-next-guide').classList.toggle('hidden', !(cfg.mode === 'upgrade_stage0' && app.jobDone));
      $('pc-recovery-next-guide').classList.toggle('hidden', !(cfg.mode === 'pc_install' && cfg.preset !== 'macos-only' && app.jobDone));
      if (cfg.mode === 'tablet_installer') {{
        nextPreview.className = 'callout ' + (unlockedFastbootOnly ? 'warn' : 'ok');
        nextPreview.innerHTML = unlockedFastbootOnly
          ? '<strong>提示：当前未选 9008 引导文件，点击下方按钮不会给平板刷机！</strong><br>下载完成后需手动让平板进入 Fastboot 执行 <code>fastboot boot</code>；若想直接由本工具一键 6 秒刷入，请点左下角「返回上一步」选好 <code>prog_firehose_ddr.elf</code> 并连接 9008。'
          : '<strong>6 秒刷入后会发生什么？</strong><br>平板自动重启约 16 秒后，屏幕直接进入 3K 中文触控界面：自动读取本机固件 → 点选双/三/单系统并调比例 → 连 Wi-Fi 全自动装齐！';
      }}

      const showSlots = cfg.mode === 'clean_slot' && !app.jobDone && Boolean(app.cleanPreview?.slot_scan);
      $('slot-picker').classList.toggle('hidden', !showSlots);
      if (showSlots) renderSlotPicker();
      const items = cfg.mode === 'clean_slot' ? [
        ['清理范围', slotScope()],
        ['双槽引导及分区表备份', app.cleanPreview?.out_dir || '（尚未读取）'],
      ] : cfg.mode === 'clean_gpt' ? [
        ['写入范围', '仅主表和尾表，保留当前引导（若当前为单系统 macOS 引导，清理后请接着走「恢复原厂安卓系统」写回原厂 boot，或直接刷入触控安装器）'],
        ['数据影响', '安卓用户数据可能丢失，macOS、Linux、共享盘及其他额外分区将被移除。'],
        ['原表诊断备份', app.cleanPreview?.out_dir || '（尚未读取）'],
      ] : cfg.mode === 'reset_boot_guard' ? [
        ['写入范围', '仅清零 8 MiB macos_nvram 启动保护计数分区，完成后逐字节回读校验并自动重启'],
        ['数据影响', '完全无损：不触碰原厂保护区、安卓数据、macOS 系统盘与个人文件、开机菜单或引导'],
        ['诊断快照备份', app.cleanPreview?.out_dir || '（尚未读取）'],
      ] : cfg.mode === 'repair_shared_data' ? [
        ['写入范围', '仅写入 LUN0 BackupGPT (20 KiB) + PrimaryGPT (24 KiB)，仅修改 shared_data 16 字节类型 GUID，完成后自动重启'],
        ['数据影响', '完全无损：sda1..sda15 原厂保护区、boot 引导与双系统全部数据逐字节不动'],
        ['原表诊断备份', app.cleanPreview?.out_dir || '（尚未读取）'],
      ] : cfg.mode === 'upgrade_stage0' ? [
        ['写入范围', '仅写入 LUN4 活动槽 boot（96 MiB），保留原安卓内核并整套换入最新正式版双系统引导，完成后逐字节回读并自动重启'],
        ['数据影响', '完全无损：不触碰 LUN0 分区表、sda1..sda15 原厂保护区、安卓数据与 macOS 系统盘'],
        ['原引导完整备份', app.cleanPreview?.out_dir || '（尚未读取）'],
      ] : [
        ['绿锁签名密钥', cfg.unlocked_bl ? (cfg.firehose_path ? '已解锁 Bootloader（9008 6 秒直刷）' : '已解锁 Bootloader（制备镜像，手动 Fastboot）') : '内置公开 AOSP 密钥（免下载）'],
      ];
      if (cfg.mode !== 'update_macos' && !isDirect9008Tool()) {{
        items.push(['目标槽位', cfg.slot.toUpperCase() + ' 槽']);
        items.push(['原厂引导备份', cfg.stock_boot || (unlockedFastbootOnly ? '（未选，制备镜像可留空）' : '（未选，请返回上一步）')]);
      }}
      if (cfg.mode === 'pc_install') {{
        const pMap = {{ 'android-macos': 'Android + macOS 双系统', 'android-linux-macos': 'Android + Linux + macOS 三系统', 'macos-only': '纯单系统 macOS' }};
        items.push(['系统组合', pMap[cfg.preset] || cfg.preset]);
        if (cfg.preset !== 'macos-only') {{
          const extra = cfg.preset === 'android-linux-macos' ? ` / Linux ${{cfg.linux_gib}}G` : '';
          const sh = cfg.shared_gib > 0 ? ` / 共享 ${{cfg.shared_gib}}G` : '';
          items.push(['空间比例', `Android ${{cfg.android_gib}}G${{extra}}${{sh}} / 其余给 macOS`]);
        }}
        items.push(['固件目录', cfg.fw_dir || '（未选，请返回上一步）']);
      }} else if (cfg.mode === 'update_macos') {{
        items.push(['推送方式', cfg.ota_channel === 'ssh' ? `局域网 SSH (${{cfg.ssh_host}})` : cfg.ota_channel]);
      }} else if (cfg.mode === 'restore_android') {{
        items.push(['恢复分区表', cfg.restore_gpt ? '是（空间还给原厂安卓）' : '否（仅还原引导）']);
      }}
      $('review-kv').innerHTML = items.map(([k, v]) => `<div class="kv-card"><div class="k">${{k}}</div><div class="v selectable">${{escapeHtml(v)}}</div></div>`).join('');
    }}

    async function refreshEdl() {{
      if (app.edlInFlight) return;
      app.edlInFlight = true;
      try {{
        const edl = await apiGet('/api/edl');
        app.edl = edl;
        const pill = $('pill-edl');
        const edlOk = Boolean(edl.connected && !edl.needs_winusb);
        pill.className = 'status-pill ' + (edlOk ? 'ok' : 'warn');
        pill.innerHTML = `<span class="dot"></span> ${{edlOk ? '已连上' : (edl.connected ? (edl.driver_missing ? '缺驱动' : '待切驱动') : '待接入')}}`;
        updateCoachBanners();
      }} catch (_e) {{}} finally {{
        app.edlInFlight = false;
      }}
    }}

    async function copyAiDiagnosticReport(triggerBtn, statusEl) {{
      const origLabel = triggerBtn ? triggerBtn.textContent : '';
      if (triggerBtn) {{
        triggerBtn.disabled = true;
        triggerBtn.textContent = '正在打包脱敏诊断信息…';
      }}
      try {{
        const resp = await fetch('/api/ai-report', {{
          cache: 'no-store',
          headers: {{ 'X-Elden-Token': TOKEN }},
        }});
        const data = await resp.json().catch(() => ({{ error: resp.statusText }}));
        if (!resp.ok) throw new Error(data.error || resp.statusText);
        const text = String(data.prompt_text || '');
        let copied = false;
        if (navigator.clipboard && navigator.clipboard.writeText) {{
          try {{
            await navigator.clipboard.writeText(text);
            copied = true;
          }} catch (_e) {{}}
        }}
        if (!copied) {{
          const ta = document.createElement('textarea');
          ta.value = text;
          ta.setAttribute('readonly', '');
          ta.style.position = 'fixed';
          ta.style.opacity = '0';
          document.body.appendChild(ta);
          ta.select();
          try {{ copied = document.execCommand('copy'); }} catch (_e) {{ copied = false; }}
          document.body.removeChild(ta);
        }}
        const okHint = '已复制脱敏诊断包，可直接粘贴给 DeepSeek / ChatGPT / Claude / 豆包获取下一步操作';
        if (copied) {{
          if (statusEl) {{
            statusEl.className = 'callout ok';
            statusEl.classList.remove('hidden');
            statusEl.textContent = '✓ ' + okHint;
          }}
          if (triggerBtn) {{
            triggerBtn.textContent = '✓ 已复制诊断包（去问 AI）';
            setTimeout(() => {{ triggerBtn.textContent = origLabel; }}, 3200);
          }}
          if (!statusEl && $('bottom-hint')) $('bottom-hint').textContent = '✓ ' + okHint;
        }} else {{
          $('txt-ai-report').value = text;
          $('dlg-ai-report').showModal();
          $('txt-ai-report').select();
          if (triggerBtn) triggerBtn.textContent = origLabel;
        }}
      }} catch (err) {{
        if (statusEl) {{
          statusEl.className = 'callout danger';
          statusEl.classList.remove('hidden');
          statusEl.textContent = '生成诊断包失败：' + err.message;
        }} else {{
          alert('生成诊断包失败：' + err.message);
        }}
        if (triggerBtn) triggerBtn.textContent = origLabel;
      }} finally {{
        if (triggerBtn) triggerBtn.disabled = false;
      }}
    }}

    function jumpToRepairSharedData() {{
      app.mode = 'repair_shared_data';
      goStepIndex(1);
    }}

    function jumpToUpgradeStage0() {{
      app.mode = 'upgrade_stage0';
      goStepIndex(1);
    }}

    let inspectionId = 0;
    async function inspectSelectedFiles() {{
      const requestId = ++inspectionId;
      const box = $('inspect-result');
      const rescueBox = $('boot-rescue-box');
      rescueBox.classList.add('hidden');
      rescueBox.innerHTML = '';
      box.classList.remove('hidden', 'ok', 'warn', 'danger');
      box.classList.add('ok');
      box.textContent = '正在体检备份文件…';
      try {{
        const res = await apiPost('/api/inspect', {{
          gpt_main0: $('inp-gpt0').value.trim(),
          gpt_backup0: $('inp-gpt0-bak').value.trim(),
          gpt_main4: $('inp-gpt4').value.trim(),
          stock_boot: $('inp-stock-boot').value.trim(),
          fw_dir: $('inp-fw-dir').value.trim(),
          slot: $('sel-slot').value,
          firehose_path: $('inp-firehose').value.trim(),
          stock_vbmeta: $('inp-stock-vbmeta') ? $('inp-stock-vbmeta').value.trim() : '',
          testkey_abl: $('inp-testkey-abl') ? $('inp-testkey-abl').value.trim() : '',
        }});
        if (requestId !== inspectionId) return;
        const lines = [];
        let hasWarn = false;
        let hasHighRisk = false;
        let hasLegacyShared = false;
        let hasLegacyStage0 = false;
        if (res.gpt) {{
          if (res.gpt.ok) {{
            app.skuGb = res.gpt.sku_gb;
            $('sel-sku').value = String(res.gpt.sku_gb);
            const tables = res.gpt.backup_checked ? '主表与尾表一致' : '已检查主表，尾表待核对';
            lines.push('存储 ' + res.gpt.sku_gb + ' GB，' + tables + '。识别到 ' + res.gpt.existing_systems.join(' / ') + ' 分区' + (res.gpt.shared ? '和共享分区' : '') + '。');
            if (res.gpt.legacy_shared_data) {{
              hasWarn = true;
              hasHighRisk = true;
              hasLegacyShared = true;
              lines.push('检测到旧版 0700 共享分区类型（会导致切回安卓触发 remoteproc-spss CrashDump），可直接点下方按钮 5 秒无损修复。');
            }}
            if (res.gpt.unknown_partitions && res.gpt.unknown_partitions.length) {{
              hasWarn = true;
              lines.push('发现额外分区：' + res.gpt.unknown_partitions.join(' / ') + '。重新分区前请确认用途。');
            }}
            if (res.gpt.already_carved) {{
              lines.push('已有 macOS 分区。保留现有分区请选择更新或重装 macOS。');
            }} else {{
              lines.push('首次缩小安卓分区前请备份个人资料。缩容后需在 Recovery 完成数据初始化。');
            }}
          }} else {{ hasWarn = true; hasHighRisk = true; lines.push('分区表异常：' + res.gpt.error); }}
        }}
        if (res.lun4) {{
          if (!res.lun4.ok) {{ hasWarn = true; hasHighRisk = true; lines.push(res.lun4.error); }}
          for (const [name, slot] of Object.entries(res.lun4.slots || {{}})) {{
            if (slot.unbootable) hasHighRisk = true;
            const status = slot.unbootable ? '已标记不可启动' : (slot.successful ? '已记录启动成功' : '尚无启动成功标记');
            lines.push(name + (slot.active ? '（当前）' : '') + ' · ' + status + ' · 剩余尝试 ' + slot.retries + ' 次');
          }}
        }} else if (res.gpt) {{
          hasWarn = true;
          lines.push('补充本机 gpt_main4.bin 可核对安卓槽位和引导分区位置。');
        }}
        if (res.gpt || res.lun4) {{
          lines.push('使用 ColorOS 或澎湃 OS 时，请核对引导备份与当前 ROM、槽位是否一致。分区表无法确认安卓数据解密和开机状态。');
        }}
        if (res.boot) {{
          if (res.boot.ok) {{
            lines.push(`绿锁路线：${{res.boot.route.summary}}`);
            if (res.boot.route.needs_oem_resign) hasWarn = true;
            const ct = res.boot.content;
            if (ct) {{
              lines.push(`引导内核体检：${{ct.label}}`);
              if (ct.stage0_legacy_recovery) {{
                hasWarn = true;
                hasLegacyStage0 = true;
                lines.push(`双系统引导提示：${{ct.advice}}`);
              }}
              if (ct.likely_rooted) {{
                hasWarn = true;
                lines.push(`Root / Ramdisk 提示：${{ct.advice}}`);
              }}
              if (!ct.has_android_kernel) {{
                hasWarn = true;
                hasHighRisk = true;
                let rescueHtml = `<strong>注意：当前选中的 boot_a.img 不含原厂安卓内核</strong><br>${{escapeHtml(ct.advice)}}`;
                if (res.boot.auto_found_stock_boot) {{
                  rescueHtml += `<div style="margin-top:8px; display:flex; align-items:center; gap:8px; flex-wrap:wrap;">` +
                    `<span>已在本机找到纯原厂备份：<code>${{escapeHtml(res.boot.auto_found_stock_boot)}}</code></span>` +
                    `<button type="button" class="btn primary sm" id="btn-use-rescue-boot">一键改用这份原厂备份</button></div>`;
                }}
                rescueBox.innerHTML = rescueHtml;
                rescueBox.classList.remove('hidden');
                const rb = $('btn-use-rescue-boot');
                if (rb && res.boot.auto_found_stock_boot) {{
                  rb.addEventListener('click', () => {{
                    $('inp-stock-boot').value = res.boot.auto_found_stock_boot;
                    inspectSelectedFiles();
                  }});
                }}
              }}
            }}
          }} else {{ hasWarn = true; hasHighRisk = true; lines.push(`引导文件异常：${{res.boot.error}}`); }}
        }}
        const oemCard = $('oem-resign-card');
        app.oemResign = (res && res.oem_resign) ? res.oem_resign : null;
        if (oemCard) {{
          const oem = res.oem_resign;
          const showOem = Boolean(oem && oem.needed && !$('chk-unlocked-bl').checked);
          oemCard.classList.toggle('hidden', !showOem);
          if (showOem) {{
            if (oem.stock_vbmeta && !$('inp-stock-vbmeta').value.trim()) $('inp-stock-vbmeta').value = oem.stock_vbmeta;
            if (oem.testkey_abl && !$('inp-testkey-abl').value.trim()) $('inp-testkey-abl').value = oem.testkey_abl;
            const st = $('oem-abl-status');
            if (st) {{
              if (app.mode === 'pc_install') {{
                st.style.color = 'var(--red)';
                st.innerHTML = '✗ 电脑端全量离线组装（绿锁）暂不支持 .259/.358 自动重签，请切换「平板 3K 触控安装器」完成免降级安装。' +
                  ' <button type="button" class="btn primary sm" id="btn-switch-tablet-installer" style="margin-left:6px;">一键切换到平板 3K 触控安装器</button>';
                const swBtn = $('btn-switch-tablet-installer');
                if (swBtn) {{
                  swBtn.addEventListener('click', () => {{
                    app.mode = 'tablet_installer';
                    goStepIndex(1);
                    inspectSelectedFiles();
                  }});
                }}
                hasWarn = true;
              }} else if (oem.abl_ok) {{
                st.style.color = 'var(--green)';
                st.textContent = '✓ ' + oem.abl_msg + ' — 现在可直接点右下角「下一步」执行免降级 6 秒刷入！';
              }} else if (oem.abl_msg) {{
                st.style.color = 'var(--red)';
                st.textContent = '✗ ' + oem.abl_msg;
                hasWarn = true;
              }} else {{
                st.style.color = 'var(--text-2)';
                st.textContent = '请选取旧版绿锁 abl.elf（选好会自动核验 AOSP testkey 公钥）。';
              }}
            }}
          }}
        }}
        if (res.fw) {{
          if (res.fw.ok) {{
            lines.push(`固件体检通过：10 个专有固件核验完好${{res.fw.sensors_pack ? '（已发现传感器包）' : ''}}`);
            if (res.fw.sensors_pack && !$('inp-sensors').value.trim()) $('inp-sensors').value = res.fw.sensors_pack;
          }} else {{ hasWarn = true; lines.push(`固件目录待补充：${{res.fw.error}}`); }}
        }}
        if (!lines.length) lines.push('请先选取至少一个备份文件后再体检。');
        box.className = 'callout ' + (hasWarn ? 'warn' : 'ok');
        const headerBar = hasHighRisk
          ? `<div style="display:flex; justify-content:space-between; align-items:center; gap:8px; margin-bottom:6px; flex-wrap:wrap;"><strong>⚠️ 体检发现关键风险，请按提示处理</strong><button type="button" class="btn sm" id="btn-inspect-copy-ai">一键复制诊断信息问 AI</button></div>`
          : '';
        const repairBtns = [];
        if (hasLegacyShared) {{
          repairBtns.push('<button type="button" class="btn primary sm" id="btn-inspect-repair-shared">一键无损修复旧版共享盘（5 秒修好安卓崩溃，保留双系统）</button>');
        }}
        if (hasLegacyStage0) {{
          repairBtns.push('<button type="button" class="btn primary sm" id="btn-inspect-upgrade-stage0">一键无损升级双系统引导（10 秒修好进不去安卓 Recovery）</button>');
        }}
        const repairAction = repairBtns.length
          ? `<div style="margin-top:9px; display:flex; align-items:center; gap:8px; flex-wrap:wrap;">${{repairBtns.join('')}}</div>`
          : '';
        box.innerHTML = headerBar + lines.map((l) => `<div>• ${{escapeHtml(l)}}</div>`).join('') + repairAction;
        if ($('btn-inspect-copy-ai')) {{
          $('btn-inspect-copy-ai').addEventListener('click', (ev) => copyAiDiagnosticReport(ev.currentTarget, null));
        }}
        if ($('btn-inspect-repair-shared')) {{
          $('btn-inspect-repair-shared').addEventListener('click', jumpToRepairSharedData);
        }}
        if ($('btn-inspect-upgrade-stage0')) {{
          $('btn-inspect-upgrade-stage0').addEventListener('click', jumpToUpgradeStage0);
        }}
      }} catch (err) {{
        if (requestId !== inspectionId) return;
        box.className = 'callout danger';
        box.textContent = '体检失败：' + err.message;
      }}
      updateCoachBanners();
    }}

    async function startJob(action, extraPayload, {{ inlineBackup = false }} = {{}}) {{
      const cfg = Object.assign(collectConfig(), extraPayload || {{}});
      app.jobRunning = true;
      app.jobDone = false;
      app.jobMode = inlineBackup ? 'inline_backup' : 'run';
      $('btn-prev').disabled = true;
      $('btn-top-back').disabled = true;

      if (inlineBackup) {{
        $('backup-inline-box').classList.remove('hidden');
        $('backup-inline-msg').classList.add('hidden');
        $('backup-inline-label').textContent = action === 'preview_clean_gpt'
          ? '正在只读备份本机主表和尾表…'
          : (action === 'preview_reset_boot_guard'
              ? '正在只读读取分区表并定位启动保护分区…'
              : (action === 'preview_repair_shared_data'
                  ? '正在只读备份主尾表并检测旧版 0700 共享盘…'
                  : (action === 'preview_upgrade_stage0'
                      ? '正在只读备份活动槽引导并检测双系统引导版本…'
                      : '正在只读备份原厂分区表与引导…')));
        $('backup-inline-prog').value = 8;
        $('backup-inline-pct').textContent = '8%';
        $('btn-backup-run').disabled = true;
        $('btn-next').disabled = true;
      }} else {{
        $('job-panel').classList.remove('hidden');
        $('job-log').textContent = '';
        $('job-banner').classList.add('hidden');
        $('btn-open-out').classList.add('hidden');
        $('job-step-label').textContent = '正在启动任务…';
        $('job-progress').value = 5;
        $('job-percent').textContent = '5%';
        updateRunGate();
      }}

      try {{
        const res = await apiPost('/api/job/start', {{ action, config: cfg }});
        app.activeJobId = res.job_id;
        app.jobNextIdx = 0;
        if (app.jobPollTimer) clearInterval(app.jobPollTimer);
        app.jobPollTimer = setInterval(pollJob, 450);
        pollJob();
      }} catch (err) {{
        app.jobRunning = false;
        $('btn-prev').disabled = false;
        $('btn-top-back').disabled = false;
        if (inlineBackup) {{
          $('backup-inline-msg').className = 'callout danger';
          $('backup-inline-msg').classList.remove('hidden');
          $('backup-inline-msg').textContent = '无法启动备份：' + err.message;
        }} else {{
          $('job-banner').className = 'callout danger';
          $('job-banner').classList.remove('hidden');
          $('job-banner').textContent = '无法启动任务：' + err.message;
        }}
        if (action === 'clean_slot') renderSlotPicker();
        if (action !== 'update_macos' && cfg.firehose_path) checkFirehose();
        updateCoachBanners();
      }}
    }}

    async function pollJob() {{
      if (!app.activeJobId) return;
      try {{
        const data = await apiGet(`/api/job/status?id=${{encodeURIComponent(app.activeJobId)}}&since=${{app.jobNextIdx}}`);
        if (app.jobMode === 'inline_backup') {{
          $('backup-inline-label').textContent = data.step_label || '正在备份…';
          $('backup-inline-prog').value = data.percent || 0;
          $('backup-inline-pct').textContent = `${{data.percent || 0}}%`;
          app.jobNextIdx = data.next_idx;
          if (data.status !== 'running') {{
            clearInterval(app.jobPollTimer);
            app.jobPollTimer = null;
            app.jobRunning = false;
            $('btn-prev').disabled = false;
            $('btn-top-back').disabled = false;
            const msg = $('backup-inline-msg');
            msg.classList.remove('hidden', 'ok', 'warn', 'danger');
            if (data.status === 'done') {{
              msg.classList.add('ok');
              if (isDirect9008Tool()) {{
                app.cleanPreview = data;
                goStepIndex(app.stepIdx + 1);
                if (app.mode === 'reset_boot_guard') {{
                  // True one-click for beginners: lossless 8 MiB Boot Guard reset runs immediately after verified preview!
                  startJob('reset_boot_guard', {{ dry_run: false, confirm_flash: true, preview_id: data.job_id }});
                }}
                return;
              }}
              if (data.shared_data_repair) {{
                msg.className = 'callout warn';
                msg.innerHTML = `<div>${{escapeHtml(data.summary || '已备份本机引导和分区表，检测到旧版 0700 共享盘。')}}</div>` +
                  `<div style="margin-top:8px;"><button type="button" class="btn primary sm" id="btn-backup-repair-shared">一键无损修复旧版共享盘（5 秒修好安卓崩溃，保留双系统）</button></div>`;
                if ($('btn-backup-repair-shared')) {{
                  $('btn-backup-repair-shared').addEventListener('click', jumpToRepairSharedData);
                }}
              }} else {{
                msg.textContent = data.summary || '已备份本机引导和分区表，请核对下方体检结果。';
              }}
              await reloadBootstrapQuiet(true);
              await inspectSelectedFiles();
            }} else if (data.status === 'cancelled') {{
              msg.classList.add('warn');
              msg.textContent = '已中止备份。';
            }} else {{
              msg.classList.add('danger');
              msg.innerHTML = `<div style="display:flex; justify-content:space-between; align-items:flex-start; gap:8px; flex-wrap:wrap;">` +
                `<span>备份未完成：${{escapeHtml(data.error || '请确认平板处于 9008 后重试。')}}</span>` +
                `<button type="button" class="btn sm" id="btn-backup-err-copy-ai">一键复制诊断信息问 AI</button></div>`;
              if ($('btn-backup-err-copy-ai')) {{
                $('btn-backup-err-copy-ai').addEventListener('click', (ev) => copyAiDiagnosticReport(ev.currentTarget, null));
              }}
            }}
            updateCoachBanners();
          }}
          return;
        }}

        if (data.lines && data.lines.length) {{
          const box = $('job-log');
          box.textContent += data.lines.join('\\n') + '\\n';
          box.scrollTop = box.scrollHeight;
          app.jobNextIdx = data.next_idx;
        }}
        $('job-step-label').textContent = data.step_label || '执行中…';
        $('job-progress').value = data.percent || 0;
        $('job-percent').textContent = `${{data.percent || 0}}%`;

        if (data.status !== 'running') {{
          clearInterval(app.jobPollTimer);
          app.jobPollTimer = null;
          app.jobRunning = false;
          $('btn-prev').disabled = false;
          $('btn-top-back').disabled = false;

          const banner = $('job-banner');
          banner.classList.remove('hidden', 'ok', 'warn', 'danger');
          if (data.status === 'done') {{
            app.jobDone = true;
            banner.classList.add('ok');
            banner.innerHTML = `<strong>执行完成</strong><br>${{escapeHtml(data.summary || '全部步骤已通过校验。')}}`;
            if (data.out_dir) {{
              app.lastOutDir = data.out_dir;
              $('btn-open-out').classList.remove('hidden');
            }}
            if (app.mode === 'clean_gpt' || app.mode === 'repair_shared_data' || (app.mode === 'clean_slot' && app.partitionNumbers.length)) {{
              $('inp-gpt0').value = '';
              $('inp-gpt0-bak').value = '';
            }}
            await reloadBootstrapQuiet();
            renderReview();
          }} else if (data.status === 'cancelled') {{
            banner.classList.add('warn');
            banner.textContent = '任务已手动中止，已生成的中间文件会安全保留。';
          }} else {{
            banner.classList.add('danger');
            banner.innerHTML = `<div style="display:flex; justify-content:space-between; align-items:center; gap:8px; flex-wrap:wrap; margin-bottom:4px;">` +
              `<strong>执行未完成</strong>` +
              `<button type="button" class="btn sm" id="btn-job-err-copy-ai">一键复制诊断信息问 AI</button></div>` +
              `<div>${{escapeHtml(data.error || '请展开下方日志查看详情。')}}</div>`;
            if ($('btn-job-err-copy-ai')) {{
              $('btn-job-err-copy-ai').addEventListener('click', (ev) => copyAiDiagnosticReport(ev.currentTarget, null));
            }}
          }}
          if (app.mode === 'clean_slot' && !app.jobDone) renderSlotPicker();
          updateCoachBanners();
        }}
      }} catch (_e) {{}}
    }}

    function openConfirmDialog(action) {{
      app.pendingAction = action;
      const needsFormat = action === 'pc_install' && app.preset !== 'macos-only';
      $('android-resize-note').classList.toggle('hidden', !needsFormat);
      const clean = action === 'clean_gpt';
      $('clean-gpt-note').classList.toggle('hidden', !clean);
      $('clean-gpt-note').textContent = clean
        ? (app.cleanPreview?.summary || '') + '安卓用户数据可能丢失，macOS、Linux 和共享分区将被移除。若当前为单系统 macOS 引导，清理后需再走「恢复原厂安卓系统」写回原厂引导或刷入触控安装器。分区表备份只用于诊断。' : '';
      $('confirm-scope').textContent = clean ? '我已备份个人资料，确认可清空数据并重建分区表' : '我已核对上方摘要，确认开始本次操作';
      $('btn-dlg-ok').textContent = clean ? '确认清理分区表' : '确认开始';
      if (action === 'clean_slot') {{
        $('clean-gpt-note').classList.remove('hidden');
        $('clean-gpt-note').textContent = slotScope() + '。' +
          (app.partitionNumbers.length ? '所选分区的数据将无法访问，原空间转为未分配空闲区（不会自动扩容安卓或 macOS，需重新分区或新建分区后方可使用）。启动菜单可能仍显示旧条目。' : '') +
          (app.targetSlot ? '该槽将在 LUN4 分区表中标记为不可启动并清空引导，依赖该槽的系统将无法启动。' : '');
        $('confirm-scope').textContent = '我已核对以上清理范围';
        $('btn-dlg-ok').textContent = '确认清理所选项';
      }} else if (action === 'reset_boot_guard') {{
        $('clean-gpt-note').classList.remove('hidden');
        $('clean-gpt-note').textContent = (app.cleanPreview?.summary || '') + '本操作完全无损，完成后将自动重启平板。';
        $('confirm-scope').textContent = '我已确认仅清零 8 MiB 启动保护分区并自动重启';
        $('btn-dlg-ok').textContent = '确认重置启动保护';
      }} else if (action === 'repair_shared_data') {{
        $('clean-gpt-note').classList.remove('hidden');
        $('clean-gpt-note').textContent = (app.cleanPreview?.summary || '') + '仅写入 44 KiB GPT 主尾表修正 16 字节类型 GUID，完成后自动重启平板。';
        $('confirm-scope').textContent = '我已确认仅修正旧版 shared_data 分区类型并自动重启';
        $('btn-dlg-ok').textContent = '确认无损修复共享盘';
      }} else if (action === 'upgrade_stage0') {{
        $('clean-gpt-note').classList.remove('hidden');
        $('clean-gpt-note').textContent = (app.cleanPreview?.summary || '') + '仅写入单个 96 MiB 活动槽引导并完成逐字节回读校验，完成后自动重启平板。';
        $('confirm-scope').textContent = '我已确认仅无损升级活动槽双系统引导并自动重启';
        $('btn-dlg-ok').textContent = '确认无损升级双系统引导';
      }}
      document.querySelectorAll('.confirm-chk').forEach((c) => {{ c.checked = false; }});
      $('btn-dlg-ok').disabled = true;
      $('dlg-confirm').showModal();
    }}

    async function reloadBootstrapQuiet(forceBackupFields = false) {{
      const data = await apiGet('/api/bootstrap');
      app.env = data.env;
      app.state = data.state;
      app.mirrors = data.mirrors;
      hydrateFromBootstrap(data, forceBackupFields);
    }}

    function hydrateFromBootstrap(data, forceBackupFields = false) {{
      const env = data.env;
      const st = data.state;
      $('sidebar-ver').textContent = `TB322FC · ${{data.release_tag}}`;
      $('host-summary').textContent = `${{env.os}} (${{env.arch}})`;

      $('btn-tool-toolkit').classList.toggle('hidden', !data.status_app_available);
      const keyPill = $('pill-key');
      if (data.bundled_key && data.bundled_key.sha1_ok) {{
        keyPill.className = 'status-pill ok';
        keyPill.innerHTML = '<span class="dot"></span> 已内置';
      }} else {{
        keyPill.className = 'status-pill warn';
        keyPill.innerHTML = '<span class="dot"></span> 自动获取';
      }}

      const isWin = env.os === 'Windows' || !env.supported_host;
      $('win-note').classList.toggle('hidden', !isWin);
      // On Windows, hide unsupported PC APFS assembly & PC OTA cards so beginners see only 100%-working routes
      const pcCard = document.querySelector('#mode-cards .action-card[data-mode="pc_install"]');
      const updCard = document.querySelector('#mode-cards .action-card[data-mode="update_macos"]');
      const tabCard = document.querySelector('#mode-cards .action-card[data-mode="tablet_installer"]');
      if (pcCard) pcCard.classList.toggle('hidden', isWin);
      if (updCard) updCard.classList.toggle('hidden', isWin);
      if (tabCard && isWin) {{
        const h3 = tabCard.querySelector('h3');
        const desc = tabCard.querySelector('.action-desc');
        if (h3) h3.textContent = '给平板装系统 / 重装或升级 macOS';
        if (desc) desc.textContent = 'Windows 原生支持！6 秒送入平板 3K 触控安装器，装新机、重装、升级或自定义单/双/三系统比例全在平板屏幕上完成。';
      }}
      $('btn-open-out').textContent = env.os === 'Darwin' ? '在访达中显示' : '打开输出目录';

      const missing = isWin
        ? [].concat(env.missing_flash || [])
        : [].concat(env.missing_flash || [], env.missing_pack || []);
      const mBox = $('env-missing-box');
      if (missing.length) {{
        mBox.classList.remove('hidden');
        const hint = isWin
          ? '推荐直接解压 EldenWizard-Windows-x64.zip 并双击 EldenWizard.exe（已内置 qdl.exe，无需手动装工具），或将 qdl.exe 加入系统 PATH。'
          : env.install_hint;
        mBox.innerHTML = `<strong>本机缺少工具：${{escapeHtml(missing.join(', '))}}</strong><br>安装建议：<code>${{escapeHtml(hint)}}</code>`;
      }} else {{
        mBox.classList.add('hidden');
      }}

      const winDrv = data.win_driver || {{}};
      const drvBox = $('win-driver-box');
      const drvHdrBtn = $('btn-install-win-drv-hdr');
      const revBtn = $('btn-tool-revert-com');
      if (revBtn) {{
        revBtn.classList.toggle('hidden', !(isWin && (winDrv.can_revert_to_com || winDrv.switched_from_com)));
      }}
      if (WIN_BRIDGE) {{
        WIN_BRIDGE.postMessage({{ type: 'winDriverState', switchedFromCom: Boolean(winDrv.switched_from_com), token: TOKEN }});
      }}
      if (drvBox && drvHdrBtn) {{
        if (isWin && winDrv.applicable) {{
          drvHdrBtn.classList.remove('hidden');
          drvHdrBtn.textContent = winDrv.installed ? '修复 9008 驱动' : '一键安装 9008 驱动';
          if (!app.winDrvBusy && !app.winDrvStickyError) {{
            drvBox.classList.toggle('hidden', Boolean(winDrv.installed) && !app.edl.needs_winusb);
          }}
        }} else {{
          drvHdrBtn.classList.add('hidden');
          drvBox.classList.add('hidden');
        }}
      }}

      if (st.firehose_path && (forceBackupFields || !$('inp-firehose').value)) {{
        $('inp-firehose').value = st.firehose_path;
        checkFirehose();
      }}
      if (st.stock_boot && (forceBackupFields || !$('inp-stock-boot').value)) $('inp-stock-boot').value = st.stock_boot;
      if (forceBackupFields || !$('inp-gpt0').value) $('inp-gpt0').value = st.gpt_main0 || '';
      if (forceBackupFields || !$('inp-gpt0-bak').value) $('inp-gpt0-bak').value = st.gpt_backup0 || '';
      if (st.gpt_main4 && (forceBackupFields || !$('inp-gpt4').value)) $('inp-gpt4').value = st.gpt_main4;
      if (st.fw_dir) {{
        if (!$('inp-fw-dir').value) $('inp-fw-dir').value = st.fw_dir;
        if (!$('inp-upd-fw').value) $('inp-upd-fw').value = st.fw_dir;
      }}
      if (st.sensors_pack && !$('inp-sensors').value) $('inp-sensors').value = st.sensors_pack;
      if (st.disk_img && !$('inp-upd-disk').value) $('inp-upd-disk').value = st.disk_img;
      if (st.root_inventory && !$('inp-upd-inv').value) $('inp-upd-inv').value = st.root_inventory;
      if (st.tablet_ssh_host) {{
        $('inp-ssh-host').value = st.tablet_ssh_host;
        $('inp-tool-ssh').value = st.tablet_ssh_host;
      }}
      $('sel-slot').value = st.slot || 'a';
      $('chk-unlocked-bl').checked = Boolean(st.unlocked_bl);

      const selM = $('sel-mirror-mode');
      selM.innerHTML = Object.entries(data.mirrors).map(([k, v]) =>
        `<option value="${{k}}" ${{k === st.mirror_mode ? 'selected' : ''}}>${{escapeHtml(v.label)}}</option>`
      ).join('');
      $('inp-mirror-custom').value = st.custom_mirror_prefix || '';
      $('inp-mirror-proxy').value = st.proxy_url || '';
      toggleMirrorFields();
      updateCoachBanners();
    }}

    function toggleMirrorFields() {{
      const v = $('sel-mirror-mode').value;
      $('fld-mirror-custom').classList.toggle('hidden', v !== 'custom');
      $('fld-mirror-proxy').classList.toggle('hidden', v !== 'proxy');
    }}

    // Native macOS window drag / zoom
    if (NATIVE_BRIDGE) {{
      document.querySelectorAll('[data-drag-region]').forEach((el) => {{
        el.addEventListener('mousedown', (ev) => {{
          if (ev.button === 0 && !ev.target.closest('button, input, select')) {{
            NATIVE_BRIDGE.postMessage({{ type: 'startDrag' }});
          }}
        }});
        el.addEventListener('dblclick', (ev) => {{
          if (!ev.target.closest('button, input, select')) {{
            NATIVE_BRIDGE.postMessage({{ type: 'zoomWindow' }});
          }}
        }});
      }});
    }}

    // Direct-click Home Action Cards -> immediately advance to Step 2 with slide animation!
    document.querySelectorAll('#mode-cards [data-mode]').forEach((card) => {{
      card.addEventListener('click', () => {{
        app.mode = card.dataset.mode;
        goStepIndex(1);
      }});
    }});

    $('btn-prev').addEventListener('click', () => goStepIndex(app.stepIdx - 1));
    $('btn-top-back').addEventListener('click', () => goStepIndex(app.stepIdx - 1));
    $('btn-next').addEventListener('click', () => {{
      const flow = currentFlow();
      const isLast = app.stepIdx === flow.length - 1;
      if (isLast) {{
        if (app.jobDone) {{
          goStepIndex(0);
        }} else if (app.mode === 'tablet_installer' && $('chk-unlocked-bl').checked && !$('inp-firehose').value.trim()) {{
          startJob('tablet_installer', {{ dry_run: false, confirm_flash: false }});
        }} else {{
          openConfirmDialog(app.mode);
        }}
      }} else if (isDirect9008Tool()) {{
        const prevAct = app.mode === 'clean_slot'
          ? 'preview_clean_slot'
          : (app.mode === 'reset_boot_guard'
              ? 'preview_reset_boot_guard'
              : (app.mode === 'repair_shared_data'
                  ? 'preview_repair_shared_data'
                  : (app.mode === 'upgrade_stage0' ? 'preview_upgrade_stage0' : 'preview_clean_gpt')));
        startJob(prevAct, {{ dry_run: false }}, {{ inlineBackup: true }});
      }} else {{
        goStepIndex(app.stepIdx + 1);
      }}
    }});

    document.querySelectorAll('#os-cards .choice-card').forEach((card) => {{
      card.addEventListener('click', () => {{
        document.querySelectorAll('#os-cards .choice-card').forEach((c) => c.classList.remove('selected'));
        card.classList.add('selected');
        app.preset = card.dataset.preset;
        refreshPresetSliders();
      }});
    }});

    document.querySelectorAll('[data-ratio]').forEach((btn) => {{
      btn.addEventListener('click', () => applyRatioPreset(btn.dataset.ratio));
    }});

    ['rng-android', 'rng-linux', 'rng-shared', 'sel-sku'].forEach((id) => {{
      $(id).addEventListener('input', () => updateLayoutPreview());
      $(id).addEventListener('change', () => updateLayoutPreview());
    }});

    $('inp-firehose').addEventListener('input', () => checkFirehose(180));
    $('inp-firehose').addEventListener('change', () => {{
      if ($('inp-stock-boot').value.trim()) inspectSelectedFiles();
    }});
    ['inp-stock-boot', 'inp-gpt0', 'inp-gpt0-bak', 'inp-gpt4', 'inp-fw-dir', 'inp-upd-fw', 'inp-upd-disk', 'inp-upd-inv', 'inp-testkey-abl', 'inp-stock-vbmeta'].forEach((id) => {{
      if (!$(id)) return;
      $(id).addEventListener('input', () => {{
        if (id === 'inp-stock-boot' && !$(id).value.trim()) app.oemResign = null;
        if (id === 'inp-testkey-abl' && app.oemResign) {{
          const v = $(id).value.trim();
          const fh = $('inp-firehose') ? $('inp-firehose').value.trim() : '';
          const vl = v.toLowerCase();
          if (v && ((fh && v === fh) || vl.includes('firehose') || vl.includes('devprg'))) {{
            app.oemResign = Object.assign({{}}, app.oemResign, {{
              abl_ok: false,
              abl_msg: '你选成了 9008 引导文件（prog_firehose_ddr.elf）！这里需要选旧版 .073/.096/.138 的约 1 MB 绿锁 abl.elf / abl.img。',
            }});
            const st = $('oem-abl-status');
            if (st) {{ st.style.color = 'var(--red)'; st.textContent = '✗ ' + app.oemResign.abl_msg; }}
          }}
        }}
        updateCoachBanners();
      }});
      $(id).addEventListener('change', () => {{
        updateCoachBanners();
        if (['inp-gpt0', 'inp-gpt0-bak', 'inp-gpt4', 'inp-stock-boot', 'inp-fw-dir', 'inp-testkey-abl', 'inp-stock-vbmeta'].includes(id)) {{
          inspectSelectedFiles();
        }}
      }});
    }});

    $('sel-slot').addEventListener('change', () => {{ refreshPrepVisibility(); inspectSelectedFiles(); }});
    $('chk-restore-gpt').addEventListener('change', () => {{
      refreshPrepVisibility();
      updateCoachBanners();
    }});
    $('sel-ota-channel').addEventListener('change', () => {{
      $('fld-ssh-host').classList.toggle('hidden', $('sel-ota-channel').value === 'local_only');
    }});

    $('chk-unlocked-bl').addEventListener('change', () => {{
      updateCoachBanners();
      if ($('inp-stock-boot').value.trim()) inspectSelectedFiles();
    }});
    $('btn-refresh-edl').addEventListener('click', refreshEdl);
    $('btn-refresh-edl-run').addEventListener('click', refreshEdl);

    async function runInstallWinDriver() {{
      const box = $('win-driver-box');
      const title = $('win-driver-title');
      const msg = $('win-driver-msg');
      const btn = $('btn-install-win-drv');
      const hdrBtn = $('btn-install-win-drv-hdr');
      const runBtn = $('btn-install-win-drv-run');
      const rRunTxt = $('edl-radar-run-text');
      app.winDrvBusy = true;
      app.winDrvStickyError = false;
      if (box) box.classList.remove('hidden', 'ok', 'danger');
      if (box) box.classList.add('warn');
      if (title) title.textContent = '正在静默安装/绑定高通官方 WHQL WinUSB 9008 驱动…';
      if (msg) msg.textContent = '请在弹出的 Windows 管理员授权窗口点「是」，约 2 秒即可完成（免 Zadig、无需拔线）。';
      if (rRunTxt && app.edl.needs_winusb) rRunTxt.innerHTML = '<strong>正在一键安装/切换高通官方 WinUSB 9008 驱动…</strong> 请在弹出的 Windows 授权窗口点「是」。';
      if (btn) btn.disabled = true;
      if (hdrBtn) hdrBtn.disabled = true;
      if (runBtn) runBtn.disabled = true;
      try {{
        const res = await apiPost('/api/install-win-driver', {{}});
        if (WIN_BRIDGE && res.switched_from_com) {{
          WIN_BRIDGE.postMessage({{ type: 'winDriverState', switchedFromCom: true, token: TOKEN }});
        }}
        if (box) box.className = 'callout ok';
        if (title) title.textContent = '高通官方 9008 WinUSB 驱动已就绪';
        if (msg) msg.textContent = '✓ ' + (res.message || '高通官方 WinUSB 9008 驱动已安装/切换完成！');
        app.winDrvBusy = false;
        await reloadBootstrapQuiet(false);
        await refreshEdl();
      }} catch (err) {{
        app.winDrvBusy = false;
        app.winDrvStickyError = true;
        if (box) box.className = 'callout danger';
        if (title) title.textContent = '9008 驱动安装/切换未完成';
        if (msg) msg.textContent = err.message;
        if (rRunTxt && app.edl.needs_winusb) rRunTxt.innerHTML = `<strong>驱动安装/切换未完成：</strong>${{escapeHtml(err.message)}}`;
      }} finally {{
        app.winDrvBusy = false;
        if (btn) btn.disabled = false;
        if (hdrBtn) hdrBtn.disabled = false;
        if (runBtn) runBtn.disabled = false;
        updateCoachBanners();
      }}
    }}
    if ($('btn-install-win-drv')) $('btn-install-win-drv').addEventListener('click', runInstallWinDriver);
    if ($('btn-install-win-drv-hdr')) $('btn-install-win-drv-hdr').addEventListener('click', runInstallWinDriver);
    if ($('btn-install-win-drv-run')) $('btn-install-win-drv-run').addEventListener('click', runInstallWinDriver);

    $('btn-import-rom-dir').addEventListener('click', async () => {{
      const btn = $('btn-import-rom-dir');
      const msg = $('rom-import-msg');
      btn.disabled = true;
      try {{
        const picked = (NATIVE_BRIDGE || WIN_BRIDGE)
          ? await nativePickPath('dir')
          : await apiPost('/api/pick-path', {{ kind: 'dir' }});
        if (!picked || !picked.path) return;
        msg.classList.remove('hidden', 'ok', 'warn', 'danger');
        msg.classList.add('ok');
        msg.textContent = '正在扫描刷机包目录…';
        const res = await apiPost('/api/scan-rom-dir', {{
          path: picked.path,
          slot: $('sel-slot').value,
        }});
        const f = res.found || {{}};
        const labels = [];
        if (f.firehose_path) {{ $('inp-firehose').value = f.firehose_path; checkFirehose(); labels.push('Firehose 引导'); }}
        if (f.stock_boot) {{ $('inp-stock-boot').value = f.stock_boot; labels.push('原厂 boot'); }}
        if (f.gpt_main0) {{ $('inp-gpt0').value = f.gpt_main0; labels.push('主分区表'); }}
        if (f.gpt_backup0) {{ $('inp-gpt0-bak').value = f.gpt_backup0; labels.push('尾部分区表'); }}
        if (f.gpt_main4) {{ $('inp-gpt4').value = f.gpt_main4; labels.push('LUN4 分区表'); }}
        if (f.stock_vbmeta && $('inp-stock-vbmeta')) {{ $('inp-stock-vbmeta').value = f.stock_vbmeta; labels.push('vbmeta 校验分区'); }}
        if (f.testkey_abl && $('inp-testkey-abl')) {{ $('inp-testkey-abl').value = f.testkey_abl; labels.push('旧版绿锁 abl'); }}
        if (f.fw_dir) {{ $('inp-fw-dir').value = f.fw_dir; labels.push('10 固件目录'); }}
        if (f.sensors_pack) {{ $('inp-sensors').value = f.sensors_pack; labels.push('传感器包'); }}

        if (res.is_third_party_or_fastboot_rom) {{
          msg.className = 'callout warn';
          msg.textContent = res.note;
        }} else if (labels.length > 0) {{
          msg.className = 'callout ok';
          msg.textContent = `已自动导入 ${{labels.length}} 项：${{labels.join('、')}}。`;
          await inspectSelectedFiles();
        }} else {{
          msg.className = 'callout warn';
          msg.textContent = res.note || '未在该目录中找到 9008 线刷文件。';
        }}
        updateCoachBanners();
      }} catch (err) {{
        msg.className = 'callout danger';
        msg.classList.remove('hidden');
        msg.textContent = '导入目录失败：' + err.message;
      }} finally {{
        btn.disabled = false;
      }}
    }});

    document.querySelectorAll('[data-pick]').forEach((btn) => {{
      btn.addEventListener('click', async () => {{
        const targetId = btn.dataset.pick;
        const kind = btn.dataset.kind;
        btn.disabled = true;
        try {{
          const res = (NATIVE_BRIDGE || WIN_BRIDGE) ? await nativePickPath(kind) : await apiPost('/api/pick-path', {{ kind }});
          if (res && res.path) {{
            $(targetId).value = res.path;
            if (targetId === 'inp-firehose') checkFirehose();
            $(targetId).dispatchEvent(new Event('change'));
            updateCoachBanners();
          }} else if (res && res.unsupported) {{
            alert('当前系统未检测到图形文件弹窗，请直接把路径粘贴到输入框中。');
          }}
        }} catch (err) {{
          alert('选取路径失败：' + err.message);
        }} finally {{
          btn.disabled = false;
        }}
      }});
    }});

    function launchBackup() {{
      startJob('backup_9008', {{ dry_run: false }}, {{ inlineBackup: true }});
    }}
    $('btn-backup-run').addEventListener('click', launchBackup);
    $('btn-coach-action').addEventListener('click', () => {{
      if (app.coachActionKind === 'install_drv') {{
        runInstallWinDriver();
      }} else if (app.coachActionKind === 'switch_tablet_installer') {{
        app.mode = 'tablet_installer';
        goStepIndex(1);
        inspectSelectedFiles();
      }} else {{
        launchBackup();
      }}
    }});

    document.querySelectorAll('.confirm-chk').forEach((chk) => {{
      chk.addEventListener('change', () => {{
        const allOk = Array.from(document.querySelectorAll('.confirm-chk')).every((c) => c.checked);
        $('btn-dlg-ok').disabled = !allOk;
      }});
    }});

    $('btn-dlg-cancel').addEventListener('click', () => $('dlg-confirm').close());
    $('btn-dlg-ok').addEventListener('click', () => {{
      $('dlg-confirm').close();
      const action = app.pendingAction || app.mode;
      startJob(action, {{ dry_run: false, confirm_flash: true, confirm_erase: isCleanup(),
        confirm_root: action === 'clean_slot' && app.partitionNumbers.length > 0 }});
    }});

    $('btn-cancel-job').addEventListener('click', async () => {{
      if (app.activeJobId) await apiPost('/api/job/cancel', {{ job_id: app.activeJobId }}).catch(() => {{}});
    }});

    $('btn-open-out').addEventListener('click', async () => {{
      if (!app.lastOutDir) return;
      if (NATIVE_BRIDGE) NATIVE_BRIDGE.postMessage({{ type: 'openFolder', path: app.lastOutDir }});
      else if (WIN_BRIDGE) WIN_BRIDGE.postMessage({{ type: 'openFolder', path: app.lastOutDir }});
      else await apiPost('/api/open-folder', {{ path: app.lastOutDir }}).catch(() => {{}});
    }});

    // Mirror sheet
    $('btn-open-mirror').addEventListener('click', () => $('dlg-mirror').showModal());
    $('btn-mirror-close').addEventListener('click', () => $('dlg-mirror').close());
    $('sel-mirror-mode').addEventListener('change', toggleMirrorFields);
    $('btn-mirror-save').addEventListener('click', async () => {{
      await apiPost('/api/state', {{
        mirror_mode: $('sel-mirror-mode').value,
        custom_mirror_prefix: $('inp-mirror-custom').value.trim(),
        proxy_url: $('inp-mirror-proxy').value.trim(),
      }});
      await reloadBootstrapQuiet();
      $('dlg-mirror').close();
    }});
    $('btn-probe-mirrors').addEventListener('click', async () => {{
      $('probe-status').textContent = '测速中…';
      $('btn-probe-mirrors').disabled = true;
      try {{
        const res = await apiPost('/api/probe-mirrors', {{
          custom_prefix: $('inp-mirror-custom').value.trim(),
          proxy_url: $('inp-mirror-proxy').value.trim(),
        }});
        $('probe-results').innerHTML = res.results.map((r) =>
          `<div>${{r.ok ? '✅' : '⚠️'}} <b>${{escapeHtml(r.mode)}}</b>：${{r.ok ? `${{r.latency_ms}} ms` : escapeHtml(r.error || '超时')}}</div>`
        ).join('');
        if (res.fastest) {{
          $('sel-mirror-mode').value = res.fastest;
          toggleMirrorFields();
          $('probe-status').textContent = `最快源：${{res.fastest}}（点保存生效）`;
        }} else {{
          $('probe-status').textContent = '均未连通，请改用本地代理或离线模式';
        }}
      }} catch (err) {{
        $('probe-status').textContent = '测速出错：' + err.message;
      }} finally {{
        $('btn-probe-mirrors').disabled = false;
      }}
    }});

    // Toolbox sheet & AI diagnostic report copy
    if ($('btn-sidebar-ai-report')) {{
      $('btn-sidebar-ai-report').addEventListener('click', (ev) => copyAiDiagnosticReport(ev.currentTarget, null));
    }}
    if ($('btn-tool-ai-report')) {{
      $('btn-tool-ai-report').addEventListener('click', (ev) => copyAiDiagnosticReport(ev.currentTarget, $('clean-cache-msg')));
    }}
    if ($('btn-ai-report-select')) {{
      $('btn-ai-report-select').addEventListener('click', () => {{
        $('txt-ai-report').focus();
        $('txt-ai-report').select();
      }});
    }}
    if ($('btn-ai-report-close')) {{
      $('btn-ai-report-close').addEventListener('click', () => $('dlg-ai-report').close());
    }}
    $('btn-open-tools').addEventListener('click', () => $('dlg-tools').showModal());
    $('btn-tools-close').addEventListener('click', () => $('dlg-tools').close());
    $('btn-tool-toolkit').addEventListener('click', () => {{
      $('dlg-tools').close();
      if (isDirect9008Tool() && !app.cleanPreview) app.mode = 'tablet_installer';
      goStepIndex(currentFlow().length - 1);
      startJob('sync_toolkit', {{ ssh_host: $('inp-tool-ssh').value.trim(), dry_run: false }});
    }});
    $('btn-tool-blackbox').addEventListener('click', () => {{
      $('dlg-tools').close();
      if (isDirect9008Tool() && !app.cleanPreview) app.mode = 'tablet_installer';
      goStepIndex(currentFlow().length - 1);
      startJob('blackbox_logs', {{ ssh_host: $('inp-tool-ssh').value.trim(), dry_run: false }});
    }});
    if ($('btn-tool-revert-com')) {{
      $('btn-tool-revert-com').addEventListener('click', async () => {{
        const btn = $('btn-tool-revert-com');
        const msg = $('clean-cache-msg');
        msg.className = 'callout warn';
        msg.classList.remove('hidden');
        msg.textContent = '正在弹出管理员授权并切回原 COM 9008 驱动…';
        btn.disabled = true;
        try {{
          const res = await apiPost('/api/revert-win-driver', {{}});
          if (WIN_BRIDGE) {{
            WIN_BRIDGE.postMessage({{ type: 'winDriverState', switchedFromCom: false, token: TOKEN }});
          }}
          msg.className = 'callout ok';
          msg.textContent = '✓ ' + (res.message || '已切回原 COM 9008 驱动！');
          await reloadBootstrapQuiet(false);
          await refreshEdl();
        }} catch (err) {{
          msg.className = 'callout danger';
          msg.textContent = '切回未完成：' + err.message;
        }} finally {{
          btn.disabled = false;
        }}
      }});
    }}
    $('btn-clean-cache').addEventListener('click', async () => {{
      const msg = $('clean-cache-msg');
      msg.classList.remove('hidden', 'ok', 'danger');
      msg.classList.add('ok');
      msg.textContent = '正在清理旧下载与组装缓存…';
      try {{
        const res = await apiPost('/api/clean-cache', {{}});
        const cnt = (res.removed || []).length;
        msg.textContent = cnt > 0
          ? `清理完成！已移除 ${{cnt}} 个旧缓存项（释放约 ${{res.freed_mib}} MiB），原厂 backups/ 备份已完好保留。`
          : '当前没有需要清理的旧缓存，原厂备份完好保留。';
      }} catch (err) {{
        msg.classList.replace('ok', 'danger');
        msg.textContent = '清理失败：' + err.message;
      }}
    }});

    // Init
    (async () => {{
      renderSidebarStepper();
      try {{
        await reloadBootstrapQuiet();
        await refreshEdl();
        setInterval(refreshEdl, 1500);
      }} catch (err) {{
        $('host-summary').textContent = '初始化失败：' + err.message;
      }}
    }})();
  </script>
</body>
</html>
"""
