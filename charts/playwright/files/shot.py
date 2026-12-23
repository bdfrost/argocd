#!/usr/bin/env python3
"""Screenshot a Home Assistant dashboard, a section of it, or one card.

Run inside the playwright pod, then copy the PNG out:

  kubectl -n playwright exec deploy/playwright -- shot /home-dashboard/home --section "Laundry & kitchen"
  kubectl -n playwright cp $(kubectl -n playwright get pod -l app=playwright -o name | cut -d/ -f2):/shots/shot.png ./shot.png

Logs in with the long-lived token in $HA_TOKEN by seeding the frontend's
localStorage, the same way a browser that already signed in would start.
"""
import argparse
import json
import os
import sys
import time

from playwright.sync_api import sync_playwright

p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
p.add_argument("path", help="dashboard path, like /home-dashboard/home")
p.add_argument("--out", default="/shots/shot.png", help="PNG to write (default /shots/shot.png)")
p.add_argument("--width", type=int, default=1280, help="viewport width; 412 for a phone (default 1280)")
p.add_argument("--height", type=int, default=1000, help="viewport height (default 1000)")
p.add_argument("--scale", type=float, default=1, help="device scale factor; 2 for screenshots people will see")
p.add_argument("--dark", action="store_true", help="render in dark mode")
p.add_argument("--section", help="only the dashboard section containing this text, like a heading")
p.add_argument("--card", help="only the card containing this text")
p.add_argument("--full", action="store_true", help="the whole dashboard, however long, not just one screen")
p.add_argument("--wait", type=int, default=5000, help="ms to let cards and templates settle (default 5000)")
a = p.parse_args()

base = os.environ.get("HA_URL", "http://home-assistant.home-assistant.svc.cluster.local").rstrip("/")
token = os.environ["HA_TOKEN"].strip()
tokens = {
    "access_token": token, "token_type": "Bearer", "expires_in": 315360000,
    "hassUrl": base, "clientId": base + "/", "refresh_token": "",
    "expires": int(time.time() * 1000) + 315360000000,
}

with sync_playwright() as pw:
    browser = pw.chromium.launch()
    ctx = browser.new_context(
        viewport={"width": a.width, "height": a.height},
        device_scale_factor=a.scale,
        color_scheme="dark" if a.dark else "light",
    )
    ctx.add_init_script("localStorage.setItem('hassTokens', JSON.stringify(%s));" % json.dumps(tokens))
    page = ctx.new_page()
    page.goto(base + a.path, wait_until="networkidle", timeout=60000)
    page.wait_for_timeout(a.wait)

    if "auth/authorize" in page.url:
        sys.exit("Not signed in: HA sent the browser to the login page. Is HA_TOKEN valid?")

    # Playwright's CSS and text matching pierce the frontend's shadow DOM.
    if a.section or a.card:
        sel = "hui-grid-section, hui-section" if a.section else "hui-card"
        target = page.locator(sel, has_text=a.section or a.card).last
        if target.count() == 0:
            sys.exit(f"Nothing found containing {a.section or a.card!r}")
        target.scroll_into_view_if_needed()
        page.wait_for_timeout(800)
        target.screenshot(path=a.out)
    elif a.full:
        # The frontend scrolls inside its own panel, not the page, so Playwright's
        # full_page sees only one screen. Grow the viewport to the content instead:
        # layout is computed for off-screen cards too, so their bottoms give the height.
        bottom = """() => {
          let max = 0;
          const walk = (root) => {
            for (const el of root.querySelectorAll('*')) {
              if (el.shadowRoot) walk(el.shadowRoot);
              if (['HUI-CARD', 'HUI-SECTION', 'HUI-GRID-SECTION'].includes(el.tagName)) {
                const r = el.getBoundingClientRect();
                if (r.height > 0) max = Math.max(max, r.bottom);
              }
            }
          };
          walk(document);
          return Math.ceil(max);
        }"""
        height = a.height
        for _ in range(3):  # a taller viewport can reflow the layout; settle on a stable height
            want = min(max(page.evaluate(bottom) + 40, a.height), 12000)
            if want == height:
                break
            height = want
            page.set_viewport_size({"width": a.width, "height": height})
            page.wait_for_timeout(1500)
        page.screenshot(path=a.out)
    else:
        page.screenshot(path=a.out)
    browser.close()

print(a.out)
