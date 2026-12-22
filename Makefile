.PHONY: app brain test test-brain test-swift test-clients test-dmg dmg dmg-verify demo serve mcp doctor bench local-dev-sign local-dev-app local-signing local-app

brain:
	python3 -m venv .venv
	.venv/bin/pip install -e "./brain[dev]"

test-brain:
	python3 -m unittest discover -s brain/tests -v

test-swift:
	./scripts/test.sh

test-clients:
	cd clients && cargo test --workspace

test: test-brain test-swift test-clients

app: brain
	./scripts/bundle.sh

# Self-contained macOS installer disk image (.dmg) packaging and verification.
# Does not install, launch Finder, modify Keychain/trust, or change `app`/`test`.
dmg:
	./scripts/dmg.sh --bundle-dir "$(or $(BUNDLE_DIR),$(CURDIR)/dist)" --output "$(or $(DMG_OUT),$(CURDIR)/dist/Canopy-release.dmg)" --mode "$(or $(DMG_MODE),release)"

dmg-verify:
	./scripts/dmg.sh --verify-only --output "$(DMG_OUT)" --mode "$(or $(DMG_MODE),release)"

test-dmg:
	./scripts/dmg-test.sh

# Opt-in checks. Values come from the environment, not from recipe text.
# Neither target is a dependency of app or test.
local-dev-sign:
	@python3 "$(CURDIR)/scripts/local-dev-identity.py" --plan

local-dev-app:
	@python3 "$(CURDIR)/scripts/local-dev-identity.py" --build

# One self-signed identity in its own keychain, for this Mac only.
local-signing:
	@python3 "$(CURDIR)/scripts/local-signing.py" create

local-app:
	@python3 "$(CURDIR)/scripts/local-signing.py" build

demo:
	PYTHONPATH=brain/src python3 -m canopy_brain.cli demo

doctor:
	PYTHONPATH=brain/src python3 -m canopy_brain.cli doctor

serve:
	PYTHONPATH=brain/src python3 -m canopy_brain.cli serve

mcp:
	PYTHONPATH=brain/src python3 -m canopy_brain.cli mcp

bench:
	PYTHONPATH=brain/src python3 -m canopy_brain.cli bench --rounds 3
