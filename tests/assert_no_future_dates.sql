-- The generator only writes days up to today, so nothing can happen after now.
-- Returns any card tap or payment dated in the future.

with events as (

    select event_id, 'card_authorisation' as source, created_at
    from {{ ref('stg_card_authorisations') }}

    union all

    select event_id, 'payment' as source, created_at
    from {{ ref('stg_payments') }}

)

select *
from events
where created_at > current_timestamp()
