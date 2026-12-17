"""Temporal factory package (Phase 0 spike and Phase 1 shadow mode).

Import concrete modules directly (``factory_temporal.workflows``,
``factory_temporal.activities``, ``factory_temporal.discovery``) so the
workflow sandbox does not import activity modules with their subprocess and
filesystem dependencies.
"""
