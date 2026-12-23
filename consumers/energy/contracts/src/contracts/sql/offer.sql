SELECT tariff, present, offered, standing, switch FROM contracts.offers WHERE household = $1 AND offer = $2
