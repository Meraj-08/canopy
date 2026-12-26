#!/bin/bash
# Offline regression subset only. Never generates a live observer sheet.
set -eu
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python=${PYTHON:-python3}
failed=0

echo "Skydive fixtures only — no timed desktop qualification"
HOME="$work" PYTHONPATH="scripts:brain/src:brain/tests${PYTHONPATH:+:$PYTHONPATH}" \
    "$python" -B -m unittest test_skydive_demo test_skydive_observer test_skydive_replay \
    test_skydive_p0_speed test_voice_intent_cohorts test_check_poster || failed=1

filter='MultiDisplayPlacementTests|WindowCaptureScopeTests|GameTests|WebTaskTests|VideoResultTests'
filter+='|MultiProfileBrowserVerificationTests|BrowserTests/(navigationBoundaries|initialStateAndZoomLimits|sourceBoundValues|routeCountExcludesOtherDestinations|routeTreatsInputAsData)'
filter+='|PosterTests/(renderAndRoundTrip|invalidPictureAndBlankTitle|layeredComposite|reopenGeneratedPosterAgainstSavedPlan)'
filter+='|VoiceTests/(whisperPartialPreviewStabilizesAndAllowsHindiHinglishCorrections|silenceProducesNoCommand|cancelledRecordingRejectsLateResult)'
CANOPY_WEB_SMOKE=0 CANOPY_VISION_TEST=0 CANOPY_TEST_BRAIN_PYTHON="$python" \
    swift test -j 1 --scratch-path "${SKYDIVE_SCRATCH:-$work/build}" \
    --filter "$filter" --xunit-output "$work/results.xml" || failed=1
# Swift can return success when a filter no longer matches any tests.
"$python" - "$work/results.xml" <<'CHECK' || failed=1
import sys
from pathlib import Path
from xml.etree import ElementTree

path = Path(sys.argv[1])
if not path.is_file():
    sys.exit("Missing Swift fixture results")
tests = list(ElementTree.parse(path).iter("testcase"))
names = [test.get("name", "") for test in tests]
required = (
    "independentPostMoveVerificationHandlesToleranceMinimumSizeNotchAndWrongDisplay",
    "movingNeighborAndOverlayNeverBecomeCaptureTargets", "scoreAllMatchups",
    "evidenceRequiresOriginalRequest", "previewThenVerify", "sourceBoundValues",
    "webKitIdenticalTitleProfilesAndDOMTableExtractionOfflineFixture",
    "reopenGeneratedPosterAgainstSavedPlan",
    "whisperPartialPreviewStabilizesAndAllowsHindiHinglishCorrections",
)
missing = [key for key in required if not any(key in name for name in names)]
skipped = [test.get("name") for test in tests if test.find("skipped") is not None]
if missing or skipped:
    sys.exit(f"Missing Swift fixtures {missing}, skipped {skipped}")
print(f"Swift fixture cases reported: {len(tests)}")
CHECK
exit "$failed"
