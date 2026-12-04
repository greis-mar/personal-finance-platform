-- A cancelled card purchase stays in the open bill: the bank keeps its installments and adds
-- one pending refund per installment, for the same amount, on the same card, whose
-- description quotes the purchase's (followed by the city). Each such refund now removes one
-- matching pending installment, the latest first, so a partial cancellation keeps the
-- installments already billed. Unmatched pending refunds are still ignored.

CREATE OR REPLACE VIEW analytics.pending_card_spending
DEFINER = CURRENT_USER SQL SECURITY DEFINER AS
WITH latest AS
(
    SELECT item_key, entity_key, scope_id, economic_date, currency, amount,
           type, status, spending_kind, deleted, merchant_label, bank_description, bank_category,
           transaction_time, original_purchase_date, installment_number, total_installments,
           installment_total_amount, spending_category, mcc, merchant_cnpj, counterparty_cnpj,
           merchant_cnae, merchant_business_name, counterparty_name, merchant_category,
           merchant_key, category_id
    FROM core.provider_versions FINAL
    WHERE resource = 'transactions'
      AND run_id IN (SELECT run_id FROM metadata.ingestion_publications)
      AND (scope_id IS NULL OR scope_id NOT IN (SELECT account_key FROM core.disabled_accounts))
    ORDER BY observed_at DESC, run_id DESC, row_order DESC
    LIMIT 1 BY item_key, entity_key
),
purchases AS
(
    SELECT * FROM latest
    WHERE NOT deleted AND status = 'PENDING' AND type = 'DEBIT' AND spending_kind = 'purchase'
        AND economic_date IS NOT NULL AND currency IS NOT NULL AND amount > 0
),
refunds AS
(
    SELECT r.item_key AS item_key, r.scope_id AS scope_id, p.bank_description AS bank_description,
           p.amount AS amount,
           row_number() OVER (PARTITION BY r.item_key, r.scope_id, p.bank_description, p.amount
                              ORDER BY r.transaction_time, r.entity_key) AS n
    FROM latest AS r
    INNER JOIN (SELECT DISTINCT item_key, scope_id, bank_description, amount FROM purchases) AS p
        ON r.item_key = p.item_key AND r.scope_id = p.scope_id AND abs(r.amount) = p.amount
    WHERE NOT r.deleted AND r.status = 'PENDING' AND r.type = 'CREDIT'
        AND r.spending_kind = 'refund' AND p.bank_description != ''
        -- ponytail: a refund quoting two purchase descriptions (one a prefix of the other,
        -- same card and amount) cancels both; key on a provider link if one ever appears.
        AND positionCaseInsensitiveUTF8(r.bank_description, p.bank_description) > 0
),
cancelled AS
(
    SELECT p.item_key AS item_key, p.entity_key AS entity_key
    FROM
    (
        SELECT item_key, entity_key, scope_id, bank_description, amount,
               row_number() OVER (PARTITION BY item_key, scope_id, bank_description, amount
                                  ORDER BY installment_number DESC, economic_date DESC,
                                           entity_key) AS n
        FROM purchases
    ) AS p
    INNER JOIN refunds AS r
        ON p.item_key = r.item_key AND p.scope_id = r.scope_id
        AND p.bank_description = r.bank_description AND p.amount = r.amount AND p.n = r.n
)
SELECT t.item_key AS item_key,
       t.economic_date AS economic_date,
       t.currency AS currency,
       t.bank_description AS description,
       t.bank_category AS bank_category,
       t.transaction_time AS transaction_time,
       t.original_purchase_date AS original_purchase_date,
       t.installment_number AS installment_number,
       t.total_installments AS total_installments,
       t.installment_total_amount AS installment_total_amount,
       t.entity_key AS transaction_key,
       t.merchant_label AS merchant_label,
       t.merchant_key AS merchant_key,
       t.category_id AS provider_category_id,
       t.mcc AS mcc,
       if(t.merchant_cnpj != '', t.merchant_cnpj, t.counterparty_cnpj) AS cnpj,
       t.merchant_cnae AS cnae,
       if(t.merchant_business_name != '', t.merchant_business_name, t.counterparty_name) AS business_name,
       t.merchant_category AS merchant_category,
       dictGetOrDefault('core.category_rule_dict', ('category_id', 'category', 'subcategory'), ('transaction', concat(toString(t.item_key), ':', toString(t.entity_key))), ('', '', '')) AS transaction_rule,
       dictGetOrDefault('core.category_rule_dict', ('category_id', 'category', 'subcategory'), ('merchant', t.merchant_key), ('', '', '')) AS merchant_rule,
       dictGetOrDefault('core.category_rule_dict', ('category_id', 'category', 'subcategory'), ('provider', t.category_id), ('', '', '')) AS provider_rule,
       dictGetOrDefault('core.category_rule_dict', ('category_id', 'category', 'subcategory'), ('mcc', ifNull(toString(t.mcc), '')), ('', '', '')) AS mcc_rule,
       dictGetOrDefault('core.category_rule_dict', ('category_id', 'category', 'subcategory'), ('provider', concat(substring(t.category_id, 1, 2), '000000')), ('', '', '')) AS group_rule,
       multiIf(
           transaction_rule.1 != '', ('transaction', transaction_rule),
           merchant_rule.1 != '', ('merchant', merchant_rule),
           provider_rule.1 != '' AND NOT endsWith(t.category_id, '000000'),
               ('provider', provider_rule),
           mcc_rule.1 != '', ('mcc', mcc_rule),
           provider_rule.1 != '', ('provider', provider_rule),
           group_rule.1 != '', ('provider', group_rule),
           ('', ('', '', ''))) AS chosen_category,
       chosen_category.2.2 AS category,
       chosen_category.2.3 AS subcategory,
       chosen_category.2.1 AS category_id,
       chosen_category.1 AS category_rule,
       t.amount AS amount
FROM purchases AS t
INNER JOIN core.credit_card_current AS a
    ON t.item_key = a.item_key AND t.scope_id = a.entity_key
WHERE (t.item_key, t.entity_key) NOT IN (SELECT item_key, entity_key FROM cancelled);
