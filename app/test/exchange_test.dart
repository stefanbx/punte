// The exchange, attacked and crashed. What must hold: it never pays without real settled money, never pays
// twice, never loses a customer's money, and a break-in can take only what is in the till.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:punte/currency.dart';
import 'package:punte/exchange.dart';
import 'package:punte/exchange_server.dart';
import 'package:punte/wallet.dart';
import 'fake_nano.dart';

void main() {
  const eur = TestCurrency.eur, usd = TestCurrency.usd, ron = TestCurrency.ron;
  final issuerKey = NanoWallet('11' * 32), tillKey = NanoWallet('77' * 32);
  late FakeNano nano;
  late Issuer issuer;
  late CurrencyWallet ana, bob;
  late Directory dir;
  late Exchange x;
  late ExchangeConfig cfg;
  late DateTime clock;
  // what happens to the till's next sends: ok | lost (never arrives) | silent (arrives, answer lost)
  late String Function() network;

  CurrencyWallet wallet(NanoWallet k, [Broadcast? b]) =>
      CurrencyWallet(k, CurrencyLedger(nano, issuerKey.account), b ?? nano.process);

  Exchange boot() => Exchange(
        wallet(tillKey, (b, t) async {
          switch (network()) {
            case 'lost':
              throw const SocketException('lost');
            case 'silent':
              await nano.process(b, t);
              throw const SocketException('silent');
          }
          return nano.process(b, t);
        }),
        Journal.open(File('${dir.path}/j')), () => cfg, now: () => clock);

  void crash() {
    x.journal.close();
    x = boot();
  }

  Future<void> give(CurrencyWallet w, TestCurrency c, int cents) async {
    await issuer.mint(w.receiveCode(c), cents);
    await w.receive(c);
  }

  Map<String, dynamic> ask(CurrencyWallet w, TestCurrency a, TestCurrency b, int cents, {String? payout, NanoWallet? signer}) {
    final k = signer ?? w.main.currencyWallet(a.code);
    final ts = clock.millisecondsSinceEpoch ~/ 1000;
    final to = payout ?? w.address(b);
    return x.quote({
      'from': a.code, 'to': b.code, 'cents': cents, 'payer': w.address(a), 'payout': to, 'ts': ts,
      'sig': k.signMsg(quoteMsg(k, a.code, b.code, cents, w.address(a), to, ts))['sig'],
    });
  }

  Future<String> pay(CurrencyWallet w, TestCurrency c, int cents) => w.send(x.till.receiveCode(c), c, cents);
  Future<int> after(CurrencyWallet w, TestCurrency c) async {
    await w.receive(c);
    return w.balance(c);
  }

  Future<void> settle([int rounds = 4]) async {
    for (var i = 0; i < rounds; i++) {
      await x.tick();
    }
  }

  setUp(() async {
    nano = FakeNano();
    issuer = Issuer(issuerKey, CurrencyLedger(nano, issuerKey.account), nano.process);
    await nano.fund(issuerKey, BigInt.from(10).pow(30));
    ana = wallet(NanoWallet('aa' * 32));
    bob = wallet(NanoWallet('bb' * 32));
    clock = DateTime.utc(2027);
    network = () => 'ok';
    cfg = ExchangeConfig({978: 1000000, 840: 900000, 946: 200000});
    dir = Directory.systemTemp.createTempSync('exchange');
    File('${dir.path}/j').createSync();
    x = boot();
    await issuer.mint(x.till.receiveCode(eur), 50000);
    await issuer.mint(x.till.receiveCode(usd), 50000);
    await issuer.mint(x.till.receiveCode(ron), 250000);
    await x.tick();
    await give(ana, eur, 5000);
  });
  tearDown(() {
    x.journal.close();
    dir.deleteSync(recursive: true);
  });

  test('stocking the till, then an honest swap', () async {
    expect(x.stock, {978: 50000, 840: 50000, 946: 250000});
    final q = ask(ana, eur, ron, 5000);
    expect(q['get'], 24875); // 50 / 0.20 = 250, less 0.5%
    final h = await pay(ana, eur, 5000);
    expect(x.status(h)['state'], 'waiting');
    await settle();
    expect(x.status(h)['state'], 'paid');
    expect(await after(ana, ron), 24875);
    expect(await ana.balance(eur), 0);
  });

  test('the whole path over HTTP, as the app does it', () async {
    final s = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => s.close(force: true));
    s.listen(ExchangeHttp(() => x).handle);
    clock = DateTime.now();
    final c = ExchangeClient('http://127.0.0.1:${s.port}', ana);
    final q = await c.quote(eur, usd, 1000);
    expect(q.get, 1105); // 10 / 0.90 = 11.11, less 0.5%, rounded down
    final h = await c.accept(q);
    await settle();
    expect((await c.status(h)).state, 'paid');
    expect(await after(ana, usd), 1105);
    await expectLater(c.quote(eur, eur, 10), throwsA(isA<ExchangeError>()));
    final web = HttpClient();
    Future<int> raw(String path, String body) async {
      final r = await web.postUrl(Uri.parse('http://127.0.0.1:${s.port}$path'));
      r.write(body);
      final a = await r.close();
      await a.drain<void>();
      return a.statusCode;
    }
    expect(await raw('/quote', 'not json'), 400);
    expect(await raw('/quote', 'x' * 9000), 400);
    expect(await raw('/nope', '{}'), 404);
    var last = 0;
    for (var i = 0; i < 70; i++) {
      last = await raw('/status', '{"payment":"x"}');
    }
    expect(last, 429);
    web.close(force: true);
  });

  group('cheating', () {
    test('a modified app cannot name its own price', () async {
      ask(ana, eur, ron, 100);
      final h = await pay(ana, eur, 99); // not what was quoted
      await settle();
      expect(x.status(h)['state'], 'refunded');
      expect(await after(ana, eur), 5000);
      expect(await after(ana, ron), 0);
    });

    test('fake money gets no payout and no refund', () async {
      final k = bob.main.currencyWallet(eur.code);
      await nano.fund(k, BigInt.from(10).pow(32));
      ask(bob, eur, ron, 5000);
      final h = await nano.rawSend(k, x.till.address(eur), mintRaw(5000, eur));
      await x.hint(978, h);
      await settle();
      expect(x.journal.swaps, isEmpty);
      expect(await after(bob, ron), 0);
    });

    test('an unsettled payment waits', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      nano.unsettled.add(h);
      await settle();
      expect(x.journal.swaps, isEmpty);
      nano.unsettled.clear();
      clock = clock.add(const Duration(minutes: 5)); // the quote was taken when the payment was first seen
      await settle();
      expect(x.status(h)['state'], 'paid');
    });

    test('nobody can redirect or forge somebody else’s swap', () {
      expect(() => ask(ana, eur, ron, 5000, payout: bob.address(ron), signer: bob.main), throwsA(isA<ExchangeError>()));
      expect(() => ask(ana, eur, ron, 5000, payout: x.till.address(ron)), throwsA(isA<ExchangeError>()));
      expect(() => ask(ana, eur, ron, 5000, payout: issuerKey.account), throwsA(isA<ExchangeError>()));
    });

    test('one quote serves one payment; an old one serves none', () async {
      ask(ana, eur, ron, 1000);
      final a = await pay(ana, eur, 1000), b = await pay(ana, eur, 1000);
      await settle();
      expect({x.status(a)['state'], x.status(b)['state']}, {'paid', 'refunded'});
      ask(ana, eur, ron, 1000);
      clock = clock.add(const Duration(minutes: 1));
      final c = await pay(ana, eur, 1000);
      await settle();
      expect(x.status(c)['state'], 'refunded');
      expect(await after(ana, ron), 4975);
      expect(await after(ana, eur), 4000);
    });

    test('limits: per swap, per day, and the stock', () async {
      expect(() => ask(ana, eur, ron, 10001), throwsA(isA<ExchangeError>()));
      cfg = ExchangeConfig(cfg.rates, maxDay: 1500);
      ask(ana, eur, ron, 1000);
      await pay(ana, eur, 1000);
      await settle();
      expect(() => ask(ana, eur, ron, 501), throwsA(isA<ExchangeError>()));
      clock = clock.add(const Duration(days: 1, seconds: 1));
      ask(ana, eur, ron, 501);
      cfg = ExchangeConfig({978: 1000000, 840: 900000, 946: 100}, maxSwap: 10000);
      expect(() => ask(ana, eur, ron, 501), throwsA(isA<ExchangeError>()));
    });

    test('quotes given while the stock was there are refunded once it is gone', () async {
      await give(bob, eur, 5000);
      cfg = ExchangeConfig({978: 1000000, 840: 900000, 946: 35000}, maxSwap: 10000, feeBps: 0);
      ask(ana, eur, ron, 5000);
      ask(bob, eur, ron, 5000); // 1428.57 + 1428.57 out of 2500
      final hs = [await pay(ana, eur, 5000), await pay(bob, eur, 5000)];
      await settle(8);
      expect({for (final h in hs) x.status(h)['state']}, {'paid', 'refunded'});
      expect(await after(ana, eur) + await after(bob, eur), 5000);
    });

    test('no chain of swaps makes a profit, even with no fee', () {
      final free = ExchangeConfig({978: 1000000, 840: 913377, 946: 201133}, feeBps: 0);
      for (var n = 1; n < 3000; n++) {
        for (final (a, b, c) in [(eur, usd, ron), (eur, ron, usd), (ron, usd, eur), (usd, ron, eur)]) {
          expect(free.convert(free.convert(n, a, b), b, a), lessThanOrEqualTo(n));
          expect(free.convert(free.convert(free.convert(n, a, b), b, c), c, a), lessThanOrEqualTo(n));
        }
      }
    });

    test('a stolen till key can spend the till and create nothing', () async {
      final k = tillKey.currencyWallet(eur.code);
      await nano.fund(k, BigInt.from(10).pow(32));
      await nano.rawSend(k, bob.address(eur), mintRaw(5000000, eur));
      expect((await bob.receive(eur)).fake, 1);
      expect(await bob.balance(eur), 0);
      expect(() => Exchange(wallet(issuerKey), x.journal, () => cfg), throwsArgumentError);
    });

    test('paused means nothing is signed; it all resolves on resuming', () async {
      ask(ana, eur, ron, 5000);
      cfg = cfg.copy(paused: true);
      expect(() => ask(ana, eur, ron, 5000), throwsA(isA<ExchangeError>()));
      final h = await pay(ana, eur, 5000);
      final before = nano.blocks.length;
      await settle();
      expect(nano.blocks.length, before);
      clock = clock.add(const Duration(hours: 1));
      cfg = cfg.copy(paused: false);
      await settle();
      expect(x.status(h)['state'], 'refunded');
      expect(await after(ana, eur), 5000);
    });
  });

  group('crashes', () {
    test('payout sent but the answer lost: not paid again after a restart', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      var n = 0;
      network = () => ++n == 2 ? 'silent' : 'ok'; // 1 = our receive, 2 = the payout
      await x.tick();
      expect(x.status(h)['state'], 'paying');
      crash();
      await settle();
      expect(x.status(h)['state'], 'paid');
      expect(await after(ana, ron), 24875);
    });

    test('a node that has not seen the payout yet does not cause a second one', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      final old = nano.heads[x.till.address(ron)]!;
      var n = 0;
      network = () => ++n == 2 ? 'silent' : 'ok';
      await x.tick();
      final signed = x.journal.swaps[h]!.hash;
      crash();
      nano.outdated[x.till.address(ron)] = old;
      await settle();
      expect(x.status(h)['hash'], signed);
      expect(await after(ana, ron), 24875);
      expect(await x.till.balance(ron), 250000 - 24875);
    });

    test('payout never sent: the same one goes out after a restart', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      var n = 0;
      network = () => ++n == 2 ? 'lost' : 'ok';
      await x.tick();
      final signed = x.journal.swaps[h]!.hash;
      crash();
      await settle();
      expect(x.status(h)['hash'], signed);
      expect(await after(ana, ron), 24875);
    });

    test('a payout that can never land is replaced, once', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      var n = 0;
      network = () => ++n == 2 ? 'lost' : 'ok';
      await x.tick();
      final signed = x.journal.swaps[h]!.hash;
      await nano.rawSend(tillKey.currencyWallet(ron.code), bob.main.account, BigInt.one); // takes its place
      crash();
      await settle(6);
      expect(x.status(h)['state'], 'paid');
      expect(x.status(h)['hash'], isNot(signed));
      expect(await after(ana, ron), 24875);
    });

    test('a line cut short by a crash is dropped; damage anywhere else stops the server', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      await settle();
      x.journal.close();
      final f = File('${dir.path}/j');
      f.writeAsStringSync('{"payment":"half', mode: FileMode.append);
      x = boot();
      expect(x.status(h)['state'], 'paid');
      crash();
      expect(x.journal.swaps.length, 1);
      x.journal.close();
      final good = f.readAsStringSync();
      f.writeAsStringSync('garbage\n$good');
      expect(() => Journal.open(f), throwsFormatException);
      f.writeAsStringSync(good);
      x = boot();
    });

    test('a lost journal never leads to paying old payments again', () async {
      ask(ana, eur, ron, 5000);
      final h = await pay(ana, eur, 5000);
      await settle();
      await after(ana, ron);
      x.journal.close();
      File('${dir.path}/j').writeAsStringSync('');
      x = boot();
      nano.open[h] = nano.blocks[h]!.link; // even if a node wrongly lists it as unclaimed
      await settle();
      expect(x.journal.swaps, isEmpty);
      expect(await after(ana, eur), 0);
      expect(await after(ana, ron), 24875);
    });

    test('random failures and restarts: every payment answered exactly once, no cent lost', () async {
      var seed = 4242;
      int rnd(int n) => (seed = (seed * 1103515245 + 12345) & 0x7fffffff) ~/ 7 % n;
      await give(bob, eur, 5000);
      final paid = <String>[];
      network = () => const ['ok', 'ok', 'lost', 'silent'][rnd(4)];
      for (var i = 0; i < 30; i++) {
        final w = rnd(2) == 0 ? ana : bob, to = rnd(2) == 0 ? usd : ron, cents = 1 + rnd(200);
        if (rnd(4) > 0) {
          try {
            ask(w, eur, to, cents);
          } on ExchangeError {
            // stock unknown for a moment: the payment below becomes a refund
          }
        }
        paid.add(await pay(w, eur, cents));
        await x.tick();
        if (rnd(3) == 0) crash();
      }
      network = () => 'ok';
      await settle(80);
      final swaps = x.journal.swaps;
      expect(swaps.keys.toSet(), paid.toSet());
      expect(swaps.values.every((s) => s.state == 'done'), true);
      expect(swaps.values.map((s) => s.hash).toSet().length, paid.length);
      expect(swaps.values.where((s) => !s.refund), isNotEmpty);
      expect(swaps.values.where((s) => s.refund), isNotEmpty);
      for (final (c, total) in [(eur, 60000), (usd, 50000), (ron, 250000)]) {
        expect(await after(ana, c) + await after(bob, c) + await x.till.balance(c), total, reason: c.symbol);
      }
      // and customers hold exactly what the journal says they were given
      final got = await ana.balance(ron) + await bob.balance(ron);
      expect(got, swaps.values.where((s) => s.to == 946).fold(0, (a, s) => a + s.get));
    });
  });

  test('settings survive a round trip and bad ones are refused', () {
    expect(ExchangeConfig.fromJson(jsonDecode(jsonEncode(cfg.toJson()))).toJson(), cfg.toJson());
    expect(() => ExchangeConfig({978: 1000000, 840: 0, 946: 1}), throwsFormatException);
    expect(() => ExchangeConfig({978: 1000000}), throwsFormatException);
  });
}
