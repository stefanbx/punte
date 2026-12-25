# The test exchange

Swaps tEUR, tUSD and tRON at fixed rates you set. **Test money only.** Read [TEST-CURRENCIES.md](TEST-CURRENCIES.md)
first.

## Why it is safe to leave online

The exchange holds a **till**, not the power to create money. You stock it from your own computer. If someone
breaks into the server they can take what is in the till, and nothing else. So keep the till small.

**The issuer key must never be on the server.** The program refuses to start with it.

The price is worked out on the server, and it pays out only against money it has checked itself, so a modified
app gains nothing. A payment that matches no open quote (wrong amount, or too late) is sent back. Each payment
gets one payout or one refund, even if the server crashes in between.

## Set it up

You need `flyctl`, and an issuer that already works (TEST-CURRENCIES.md). In `app/`, on your own computer:

    dart run bin/exchange.dart keygen till.key          # keep it out of git; back it up offline

In `deploy/exchange/fly.toml`, set `app` to a name of your own and `PUNTE_TEST_ISSUER` to your issuer address.
Then, from the repository root:

    fly apps create <name>
    fly volumes create exchange_data --size 1 --region fra --app <name>
    fly secrets import --app <name> < app/till.key
    fly deploy --config deploy/exchange/fly.toml --ha=false

Set the rates (the value of one unit in tEUR; these numbers are only examples) and get the till's codes:

    fly ssh console --app <name> -C "exchange init tUSD=0.90 tRON=0.20"
    fly ssh console --app <name> -C "exchange codes"

Stock the till from your own computer, once per currency:

    dart run bin/issuer.dart issue "punte-test:978:nano_..." 500

Build the app with the button switched on:

    flutter build apk --release --target-platform android-arm64 \
      --dart-define=PUNTE_TEST_ISSUER=nano_... --dart-define=PUNTE_TEST_EXCHANGE=https://<name>.fly.dev

## Run it

Each of these goes inside `fly ssh console --app <name> -C "..."`:

| Command | What it does |
|---|---|
| `exchange status` | rates, limits and what is in the till |
| `exchange pause` | off switch: signs nothing until `exchange resume` |
| `exchange set-rate tRON=0.21` | new price for new quotes |

The fee (0.5%) and the limits (worth 100 tEUR per swap, 1,000 tEUR per day) are in `/data/exchange.json`.
`max_swap` and `max_day` there are in cents.

## Rules for whoever runs it

- **One server only.** Never scale it to two machines or use the same till key elsewhere: both could answer the
  same payment. On one disk a second copy refuses to start; on separate disks nothing can stop it.
- **Keep the `/data` volume.** It holds the journal of who was paid. If it is lost, `init` refuses until you say
  `--again`. Old payments are then never paid twice, but a swap that was cut off has to be settled by hand.
- **After a restart, open quotes are forgotten.** Payments already on their way are refunded.

## Known limits

- Rates are fixed. A wrong or outdated rate lets people drain the till, up to the daily limit.
- The daily limit is shared by everyone, so one person can use it up.
- Payouts need the Punte node (`PUNTE_NODE`) for proof-of-work. While it is down, swaps wait.
- One payout per currency goes out every few seconds. Fine for a test, too slow for many users.
