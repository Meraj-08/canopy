.PHONY: app brain test test-brain test-swift test-clients demo serve mcp doctor bench local-dev-sign local-dev-app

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

# Opt-in checks. Values come from the environment, not from recipe text.
# Neither target is a dependency of app or test.
local-dev-sign:
	@python3 "$(CURDIR)/scripts/local-dev-identity.py" --plan

local-dev-app:
	@python3 "$(CURDIR)/scripts/local-dev-identity.py" --build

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
