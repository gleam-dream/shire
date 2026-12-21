-- Move the counter by what a hold takes, or gives back when negative.
UPDATE inventory.skus SET taken = taken + $2 WHERE sku = $1
