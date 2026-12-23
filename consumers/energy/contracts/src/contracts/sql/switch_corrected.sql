SELECT EXISTS (
  SELECT FROM contracts.offers o
  JOIN contracts.offer_months m USING (household, offer)
  JOIN contracts.uses u USING (household, month)
  WHERE household = $1 AND o.switch = $2 AND u.version > m.version
) AS corrected
