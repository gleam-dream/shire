-- One SKU's stock, and what its holds take of it.
SELECT stock, taken FROM inventory.skus WHERE sku = $1
