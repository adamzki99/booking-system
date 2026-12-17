import sys
from pathlib import Path

_TEMPORAL_ROOT = Path(__file__).resolve().parents[1]
if str(_TEMPORAL_ROOT) not in sys.path:
    sys.path.insert(0, str(_TEMPORAL_ROOT))
