"""Private stdio bridge for Browser Use 1.x. Only the fixture tab and button actions."""
import asyncio
import json
import os
import sys

from browser_use import Browser


async def main():
    browser = Browser(cdp_url=sys.argv[1])
    try:
        os.environ.update(await browser.start())
        # The helpers bind BU_NAME at import time.
        from browser_harness import helpers

        helpers.NAME = os.environ["BU_NAME"]
        helpers.switch_tab(sys.argv[2])
        print("ready", flush=True)
        buttons = {}
        for line in sys.stdin:
            action = json.loads(line)
            if action == "snapshot":
                buttons = dict(helpers.js("""Array.from(document.querySelectorAll('button'), b => {
                    const r = b.getBoundingClientRect();
                    return [b.innerText, [r.x+r.width/2, r.y+r.height/2]]
                })"""))
                result = list(buttons)
            else:
                helpers.click_at_xy(*buttons[action["press"]])
                result = True
            print(json.dumps(result), flush=True)
    finally:
        await browser.stop()


if __name__ == "__main__":
    asyncio.run(main())
