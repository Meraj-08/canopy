"""Visual pointer-model lane (Dexter-1) and hybrid AX -> Pointer -> Vision target resolver."""

from .dexter import DexterPointerClient, PointerResult, validate_dexter_url
from .grounding import GroundedTarget, TargetResolver

__all__ = [
    "DexterPointerClient",
    "GroundedTarget",
    "PointerResult",
    "TargetResolver",
    "validate_dexter_url",
]
