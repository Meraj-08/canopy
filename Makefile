.PHONY: app brain test test-brain test-swift test-clients demo serve mcp doctor bench local-dev-sign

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

# Opt-in plan for one existing local identity. Not a dependency of app or test.
# Does not sign, read or write a keychain, create a certificate, or change trust.
local-dev-sign:
	@if [ -z "$(CANOPY_LOCAL_DEV_IDENTITY)" ]; then echo "CANOPY_LOCAL_DEV_IDENTITY is required" >&2; exit 2; fi
	@if [ -z "$(CANOPY_LOCAL_DEV_IDENTITIES_FILE)" ]; then echo "CANOPY_LOCAL_DEV_IDENTITIES_FILE is required" >&2; exit 2; fi
	@python3 "$(CURDIR)/scripts/local-dev-identity.py" --plan --identity "$(CANOPY_LOCAL_DEV_IDENTITY)" --catalog "$(CANOPY_LOCAL_DEV_IDENTITIES_FILE)"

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
