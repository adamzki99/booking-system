"""Phase 0 Temporal spike package for the factory.

Import concrete modules directly (``factory_temporal.workflows``,
``factory_temporal.activities``) so the workflow sandbox does not import the
activity module with its subprocess and filesystem dependencies.
"""
