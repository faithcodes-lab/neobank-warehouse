-- Money can only move after the card tap that asked for it, and a refund can
-- only come after the capture it gives back. Returns the transactions where a
-- capture or refund is dated before the tap, or a refund before its capture.

select
    transaction_id,
    authorised_at,
    settled_at,
    refunded_at
from {{ ref('fct_transactions') }}
where settled_at < authorised_at
    or refunded_at < authorised_at
    or refunded_at < settled_at