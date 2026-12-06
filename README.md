# neobank-warehouse

[![pipeline](https://github.com/faithcodes-lab/neobank-warehouse/actions/workflows/pipeline.yml/badge.svg)](https://github.com/faithcodes-lab/neobank-warehouse/actions/workflows/pipeline.yml)
[![dbt ci](https://github.com/faithcodes-lab/neobank-warehouse/actions/workflows/dbt-ci.yml/badge.svg)](https://github.com/faithcodes-lab/neobank-warehouse/actions/workflows/dbt-ci.yml)

A dimensional data warehouse for a retail bank, built on BigQuery and dbt, rebuilt and tested
every morning by GitHub Actions.

Retail banking runs on separate backend services: one owns customers, one owns accounts, one owns
card authorisation, one owns payments. Each is tuned for transactional throughput, which makes
them the wrong place to answer questions. Querying the card service to produce a spend report
competes with the traffic that approves payments.

This warehouse is the analytical copy. Service events land unmodified, then get modelled into a
star schema that supports reporting, finance and regulatory use cases.

## At a glance

As of 4 December 2026. The numbers grow by a day each morning.

| | |
|---|---|
| History | 1 July 2026 to 3 December 2026, one more day added each morning |
| Customers | 502 customer versions, 70 of them after a country move or closure |
| Accounts | 514 account versions |
| Card transactions | 68,701 approved taps: 64,269 settled, 3,186 pending, 1,246 reversed |
| Daily balances | 59,093 account days |
| Checks per run | 12 models and 80 tests, all passing |
| Schedule | every day at 06:17 UTC |

## Dashboard

[Neobank card spending](https://datastudio.google.com/reporting/abeedc96-cad6-4d85-8091-d0e076b9d775)
is a Looker Studio report on `analytics_marts`, refreshed by the same morning run. Pick one
currency at a time, because euros, pounds and dollars are never added together. It shows daily
spend at the till, net spend by customer country (taken from the customer's version on the day
of the tap), taps by status, and net spend by merchant category.

![The Looker Studio dashboard, showing euro card spending](docs/images/dashboard.png)

## Architecture

```
generator (Python)         stands in for the bank's backend services
        |
        v
NDJSON files               one file per source per day, imperfect by design
        |
        v
   raw  every line kept as JSON, partitioned by ingestion date, never edited
        |
        v
staging one model per source: renamed, typed, payloads flattened, duplicates resolved
        |
        v
  marts conformed dimensions and facts
```

Each layer has exactly one responsibility. Raw is the audit trail and the rebuild point: if a
transformation turns out to be wrong, the whole warehouse can be rebuilt from it without going
back to the source systems. Reloading a day replaces that day's partition, so a load can be rerun
safely. Staging is mechanical and holds no business logic. Marts is where modelling decisions
live.

[docs/architecture.md](docs/architecture.md) has the full picture: every model and where it comes
from, plus the card payment sequence that makes the modelling awkward, since one tap produces two
events days apart with possibly different amounts.

## Source data

A generator produces events in the shape real services emit them, which means imperfect by
design:

- the same event delivered more than once, with a later ingestion timestamp
- events arriving out of order and after the period they belong to
- a payload schema that changes partway through the history, v1 and v2 coexisting
- optional and nullable fields that are absent rather than empty
- timestamps in mixed timezone offsets
- new accounts that miss the nightly accounts extract for a day or two, so their card taps arrive
  first
- a six hour outage on the card feed, followed by a burst of delayed events
- a day with no account snapshot at all, which can never be recovered

A pipeline that only works against clean input is not a pipeline. Handling this is the substance
of the project rather than an edge case bolted on at the end.

Each imperfection, with real scenarios and what staging has to do about it, is decided in
[ADR 3](docs/adr/0003-imperfect-source-data.md).

## Dimensional model

| Model | Grain |
|---|---|
| `dim_customer` | one row per customer per version |
| `dim_account` | one row per account per version |
| `dim_merchant` | one row per merchant |
| `dim_date` | one row per calendar day, 2020 to the end of next year |
| `fct_transactions` | one row per approved card tap, with its settlement and refund |
| `fct_card_authorisations` | one row per authorisation attempt, declined ones included |
| `fct_account_daily_balance` | one row per account per day |

`dim_customer` and `dim_account` are slowly changing type 2. A new version starts when a
customer's country or closing date changes, or when an account's status or closing date changes.
The old version is closed off with a `valid_to` date and the new one opens. Overwriting in place
would be simpler, and it would silently rewrite history: a report run against last quarter would
reflect this quarter's attributes. Type 2 costs more storage and more join complexity, and it is
the only way to answer what a figure looked like as at a past date.

`fct_account_daily_balance` is semi additive: balances can be summed across accounts on one day,
never across days.

Every model declares its grain, carries a description, and has at least one test.

## Pipeline

The [pipeline workflow](.github/workflows/pipeline.yml) runs every morning at 06:17 UTC, off the
hour because GitHub drops scheduled runs at the top of the hour when it is busy:

1. generate every day from 1 July 2026 up to the day before the run
2. load the files into `raw`
3. check source freshness, and stop if any feed is more than 2 days old
4. build and test every model into the `analytics_*` datasets

A failed step turns the run red and GitHub emails the owner. Because every run rebuilds from raw,
a missed run heals itself the next morning.

Three dbt targets keep the environments apart, so a test build can never overwrite what people
read:

| Target | Datasets | Built by |
|---|---|---|
| dev | `dbt_dev_staging`, `dbt_dev_marts` | me, on my laptop |
| ci | `dbt_ci_staging`, `dbt_ci_marts` | every pull request |
| prod | `analytics_staging`, `analytics_marts` | the daily run, from `main` |

## Testing

Schema level tests cover uniqueness, nullability and referential integrity. Beyond those, tests
assert things that are true of the business rather than of the table:

- the money in and out of each account's daily balance matches its payments
- an authorisation always precedes its settlement
- no transaction is dated in the future

A test suite that only checks for nulls will pass while the numbers are wrong.

Every pull request into `develop` or `main` runs the full `dbt build` in CI, and a ruleset blocks
the merge until it passes. Here it is stopping a pull request that broke a test on purpose:

![A pull request blocked because a required dbt check failed](docs/images/ci-merge-blocked.png)

The tests have already earned their place. On 4 December the daily run went red because card taps
arrived for `acc_0486` before the accounts extract had caught the account. That is a late
arriving dimension, which the generator produces on purpose. The account tests now give recent
rows 3 days to find their account (2 days late, plus 1 for taps just before local midnight, which
fall on the previous UTC day), while anything older is still tested strictly.

## Decisions

| Decision | Why |
|---|---|
| Raw keeps each line as one JSON column | Schema changes in the source cannot break a load. [ADR 4](docs/adr/0004-raw-tables-store-json.md) |
| SCD2 built from daily snapshots with window functions | The sources send full snapshots, not change events, so versions are found by comparing each day with the one before |
| An account's first version starts on its opening day | Some accounts are first seen in the extract a day or two after opening, and their earliest taps still need a version to join to |
| Declined taps stay out of `fct_transactions` | No money moves on a decline. They stay in `fct_card_authorisations` for decline analysis |
| Full rebuild every run, not incremental | At this size a rebuild takes under a minute in dbt, and it heals missed runs and late data for free |
| All dates in UTC | One clock for every source. The cost is that a tap just after local midnight lands on the previous UTC day |
| Grace period on account tests | Matches a known, documented delay instead of switching the test off |

## Running it yourself

You need Python 3.12, a Google Cloud project with BigQuery, and the `gcloud` CLI.

```bash
python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
gcloud auth application-default login
bq mk --location=EU raw
cp profiles.yml.example ~/.dbt/profiles.yml   # then set your project id

.venv/bin/python generator/generate.py        # writes data/ up to the day before today
.venv/bin/python loader/load.py               # loads it into raw, about 35 minutes
.venv/bin/dbt build                           # builds and tests into dbt_dev_*
```

The project id is set in `loader/load.py` and `ci/profiles.yml`. The generator's random seed is
fixed, so the same day always produces the same data.

## Roadmap

What I would do next, roughly in order of value:

- **Stateful generator** ([#51](https://github.com/faithcodes-lab/neobank-warehouse/issues/51)):
  make one new day per run instead of regenerating the whole history
- **Incremental models**: once data is appended rather than rebuilt, build only the new days
- **Faster loader**: one load job per source instead of one per file, to bring the load under a
  few minutes
- **Workload Identity Federation**: let GitHub Actions sign in to Google Cloud without a stored
  key
- **Inferred members**: a placeholder row for accounts that have not arrived yet, so dashboards
  never drop a late account's taps
- **Customer history from signup**: start each customer's first version on their signup date,
  so the 21 taps made just after local midnight on 1 July get a country instead of Unknown
- **Local dates**: keep each tap's local date beside the UTC one, so a tap just after midnight
  on an account's opening day still finds its account (the other 26 Unknown taps)
- **Ledger model**: double entry postings with a test that every transaction sums to zero
- **Spending abroad** ([#39](https://github.com/faithcodes-lab/neobank-warehouse/issues/39)):
  taps in a foreign currency with exchange rates
- **City moves** ([#40](https://github.com/faithcodes-lab/neobank-warehouse/issues/40)): moves
  within a country, for richer SCD2 history
- **dbt docs site** ([#38](https://github.com/faithcodes-lab/neobank-warehouse/issues/38)):
  publish the lineage graph and column docs
- **Alerts and cost monitoring**: a Slack message on failure, and a check on bytes scanned per run

## Stack

BigQuery, dbt core 1.12 with the BigQuery adapter, Python 3.12, GitHub Actions.

## Repository conventions

One branch per unit of work, everything through a pull request, and a ruleset that blocks merges
into `develop` and `main` until CI passes. Design decisions are recorded as ADRs in `docs/adr/`,
including the ones that were reversed.

See [CONTRIBUTING.md](CONTRIBUTING.md) for the rest.
