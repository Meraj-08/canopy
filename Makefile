.PHONY: app brain test test-brain test-swift demo serve mcp doctor bench

brain:
	python3 -m venv .venv
	.venv/bin/pip install -e "./brain[dev]"

test-brain:
	python3 -m unittest discover -s brain/tests -v

test-swift:
	./scripts/test.sh

test: test-brain test-swift

app: brain
	./scripts/bundle.sh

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
