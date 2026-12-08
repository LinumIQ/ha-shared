"""Shared core of the LinumIQ companion integrations.

A companion integration adds its product's app repository to the Supervisor,
installs and starts the app, and shows the app's status. Everything that does
not depend on the product lives in this package; each integration describes
its product with a `product.Product` and keeps its own entities and texts.
"""
