# Test currencies (tEUR, tUSD, tRON)

**Test only. They are worth nothing.** Off unless a build names an issuer. Payments travel on the real
Nano network, on tiny amounts of real XNO: 1.00 rides on 0.0001 XNO.

## How a payment is labelled

    raw = cents × 10^24 + spare        last three digits: 978 = tEUR, 840 = tUSD, 946 = tRON

The digits are a claim, not proof. Anyone can send an amount ending in 978.

## Why a small transaction can't make anyone rich

The app counts a payment only if its money can be followed back to the one issuer account:

- only the issuer's sends create money;
- anyone else can pass on only what they really held at that moment;
- what goes back to the issuer is destroyed.

Every block is re-hashed and every counted payment's signature checked on the phone. Incoming payments must
also be confirmed by at least two Nano nodes. False payments are never claimed; anything that can't be
checked is not accepted. The full rule is at the top of `app/lib/currency.dart`, and the attacks tried
against it are in `app/test/currency_test.dart`.

## What it does not protect against

- **A stolen issuer key.** Whoever has it can create money. Keep it on one computer, with an offline backup.
  `supply` shows everything ever created, so compare it with your own records.
- **A modified app.** It can show its owner any number, but other people's apps will not accept that money.
- **Nano nodes working together.** If the nodes asked all lie, they could show a payment that never settled
  (they still can't create money). One operator's nodes count as separate if they have separate addresses.
- **A user's stolen seed**, as with any wallet.

## Try it

On the issuer's computer, in `app/`:

    dart run bin/issuer.dart keygen          # once; prints the issuer address
    # send that address a little XNO, then:
    dart run bin/issuer.dart fund
    flutter build apk --release --target-platform android-arm64 --dart-define=PUNTE_TEST_ISSUER=nano_...

In the app: Wallet → Test currencies → Receive → copy the code. Then:

    dart run bin/issuer.dart issue "punte-test:978:nano_..." 50.00
    dart run bin/issuer.dart redemptions accept
    dart run bin/issuer.dart supply

To return money, a user sends it to `punte-test:978:<issuer address>`. There is no exchange button: to
swap currencies, the user returns one and the issuer issues the other.

Use the issuer account for nothing else: any amount it sends ending in 978, 840 or 946 is new money.

## Known limits

- Android and iOS only, not the web version.
- The app re-checks history after each restart; long histories (over 5,000 blocks) are refused.
- Everything is public on the Nano ledger, including amounts.
