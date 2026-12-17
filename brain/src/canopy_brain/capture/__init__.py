"""Screen capture ring buffer, perceptual change gating, and multi-display geometry."""

from .displays import DisplayLayout
from .ring import CapturedFrame, FrameRingBuffer

__all__ = ["CapturedFrame", "DisplayLayout", "FrameRingBuffer"]
