-- Goods that leave with a confirmed hold: they are neither taken nor in stock.
UPDATE inventory.skus SET taken = taken - $2, stock = stock - $2 WHERE sku = $1
