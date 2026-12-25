// The test-currency rule, attacked. Everything runs against an in-memory ledger that enforces Nano's own
// rules (signatures, no forks, no overspending of XNO, each send received once) and nothing more, because
// that is all the real network does: it has no idea what a currency tag means. Every "get rich" attempt
// below is a block the real network would happily accept.
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:nanodart/nanodart.dart';
import 'package:punte/currency.dart';
import 'package:punte/wallet.dart';

class FakeNano extends LedgerSource {
  final Map<String, LedgerBlock> blocks = {};
  final Map<String, String> heads = {};
  final Map<String, String> open = {}; // unclaimed send -> destination pub
  final Set<String> unsettled = {};
  int votes = 4, reads = 0;

  Future<Map<String, dynamic>?> process(Map<String, dynamic> j, String subtype) async {
    final b = LedgerBlock.parse(j);
    if (b == null || !b.signedByOwner()) return {'ok': false, 'error': 'bad signature'};
    if ((heads[b.account] ?? zeroHash) != b.previous) return {'ok': false, 'error': 'fork'};
    final before = b.previous == zeroHash ? BigInt.zero : blocks[b.previous]!.balance;
    if (b.balance > before) {
      final src = blocks[b.link];
      if (src == null || open[b.link] != b.pub) return {'ok': false, 'error': 'unreceivable'};
      if (blocks[src.previous]!.balance - src.balance != b.balance - before) {
        return {'ok': false, 'error': 'balance mismatch'};
      }
      open.remove(b.link);
    } else if (b.balance < before) {
      open[b.hash] = b.link;
    }
    blocks[b.hash] = b;
    heads[b.account] = b.hash;
    return {'ok': true, 'hash': b.hash};
  }

  /// Give an account plain XNO, as if bought on an exchange.
  final _bank = NanoWallet('ee' * 32);
  Future<void> fund(NanoWallet w, BigInt raw) async {
    if (!heads.containsKey(_bank.account)) {
      final g = LedgerBlock.parse(_bank.signStateBlock(
          previous: zeroHash, representative: _bank.account,
          balance: BigInt.from(10).pow(37), link: '1' * 64))!;
      blocks[g.hash] = g;
      heads[_bank.account] = g.hash;
    }
    await rawReceive(w, await rawSend(_bank, w.account, raw));
  }

  // What an attacker can do with their own key and no Punte app in the way.
  Future<String> rawSend(NanoWallet w, String to, BigInt raw) async {
    final h = heads[w.account]!;
    final r = await process(
        w.signStateBlock(previous: h, representative: w.account,
            balance: blocks[h]!.balance - raw, link: w.pubOf(to)), 'send');
    expect(r!['ok'], true, reason: '${r['error']}');
    return r['hash'] as String;
  }

  Future<void> rawReceive(NanoWallet w, String hash) async {
    final src = blocks[hash]!;
    final amount = blocks[src.previous]!.balance - src.balance;
    final h = heads[w.account];
    final r = await process(
        w.signStateBlock(previous: h ?? zeroHash, representative: w.account,
            balance: (h == null ? BigInt.zero : blocks[h]!.balance) + amount, link: hash), 'receive');
    expect(r!['ok'], true, reason: '${r['error']}');
  }

  @override
  Future<LedgerBlock?> block(String hash) async { reads++; return blocks[hash]; }
  @override
  Future<String?> frontier(String account) async => heads[account];
  @override
  Future<int> confirmations(String hash) async => unsettled.contains(hash) ? 0 : votes;
  @override
  Future<Map<String, String>> receivables(String account) async {
    final pub = NanoAccounts.extractPublicKey(account).toUpperCase();
    return {for (final e in open.entries) if (e.value == pub) e.key: blocks[e.key]!.account};
  }
}

class LyingNano extends LedgerSource {
  final FakeNano real;
  final Map<String, LedgerBlock> lies = {};
  final Map<String, String> falseHeads = {};
  LyingNano(this.real);
  @override
  Future<LedgerBlock?> block(String h) async => lies[h] ?? await real.block(h);
  @override
  Future<String?> frontier(String a) async => falseHeads[a] ?? await real.frontier(a);
  @override
  Future<int> confirmations(String h) async => 99;
  @override
  Future<Map<String, String>> receivables(String a) => real.receivables(a);
}

void main() {
  const eur = TestCurrency.eur, ron = TestCurrency.ron;
  final issuerKey = NanoWallet('11' * 32);
  late FakeNano nano;
  late CurrencyLedger ledger;
  late Issuer issuer;
  late CurrencyWallet ana, bob, mallory;

  CurrencyLedger freshLedger([LedgerSource? src]) => CurrencyLedger(src ?? nano, issuerKey.account);
  CurrencyWallet wallet(String seed) => CurrencyWallet(NanoWallet(seed), freshLedger(), nano.process);
  NanoWallet keyOf(CurrencyWallet w, TestCurrency c) => w.main.currencyWallet(c.code);

  setUp(() async {
    nano = FakeNano();
    ledger = freshLedger();
    issuer = Issuer(issuerKey, ledger, nano.process);
    ana = wallet('aa' * 32);
    bob = wallet('bb' * 32);
    mallory = wallet('cc' * 32);
    await nano.fund(issuerKey, BigInt.from(10).pow(30));
  });

  Future<void> give(CurrencyWallet w, TestCurrency c, int cents) async {
    await issuer.mint(w.receiveCode(c), cents);
    await w.receive(c);
  }

  group('honest use', () {
    test('issue, pay on, pay part back, redeem', () async {
      await give(ana, eur, 5000);
      expect(await ana.balance(eur), 5000);
      await ana.send(bob.receiveCode(eur), eur, 1234);
      await bob.receive(eur);
      expect(await ana.balance(eur), 3766);
      expect(await bob.balance(eur), 1234);
      await bob.send(ana.receiveCode(eur), eur, 1);
      await bob.send(payCode(eur, issuerKey.account), eur, 1233);
      expect(await bob.balance(eur), 0);
      final back = await issuer.redemptions(eur);
      expect(back.real.single.cents, 1233);
      await issuer.accept(back.real.single);
      expect(await issuer.supply(eur), (minted: 5000, redeemed: 1233));
      await ana.receive(eur);
      expect(await ana.balance(eur), 5000 - 1233);
    });

    test('a balance can be spent one cent at a time to the last cent', () async {
      await give(ana, eur, 40);
      for (var i = 0; i < 40; i++) {
        await ana.send(bob.receiveCode(eur), eur, 1);
      }
      await bob.receive(eur);
      expect(await ana.balance(eur), 0);
      expect(await bob.balance(eur), 40);
      await bob.send(ana.receiveCode(eur), eur, 40);
      expect(await bob.balance(eur), 0);
    });

    test('the issuer picks up plain XNO, but not a labelled payment', () async {
      await nano.fund(keyOf(mallory, eur), BigInt.from(10).pow(30));
      await nano.rawSend(keyOf(mallory, eur), issuerKey.account, BigInt.from(10).pow(28));
      await nano.rawSend(keyOf(mallory, eur), issuerKey.account, mintRaw(5000, eur));
      expect(await issuer.claimFunding(), BigInt.from(10).pow(28));
      expect((await issuer.redemptions(eur)).fake, 1);
    });

    test('currencies do not mix, and a code for another currency is refused', () async {
      await give(ana, eur, 5000);
      await give(ana, ron, 100);
      expect(await ana.balance(ron), 100);
      expect(() => ana.send(bob.receiveCode(ron), eur, 100), throwsA(isA<PaymentRefused>()));
      expect(() => ana.send(bob.main.account, eur, 100), throwsA(isA<PaymentRefused>()));
    });

    test('the wallet refuses to overspend', () async {
      await give(ana, eur, 100);
      await expectLater(ana.send(bob.receiveCode(eur), eur, 101), throwsA(isA<PaymentRefused>()));
      expect(await ana.balance(eur), 100);
    });

    test('two sends pressed at once do not fork each other', () async {
      await give(ana, eur, 100);
      await Future.wait([
        ana.send(bob.receiveCode(eur), eur, 60),
        ana.send(bob.receiveCode(eur), eur, 40),
      ]);
      await bob.receive(eur);
      expect(await bob.balance(eur), 100);
    });

    test('an account out of spare raw says so, and a top-up from its own wallet fixes it', () async {
      await give(ana, eur, 100);
      // a rude payer hands over the bare minimum: exactly enough raw for one tag
      final bare = BigInt.from(100) * centRaw + BigInt.from(978);
      await bob.receive(eur);
      final hash = await nano.rawSend(keyOf(ana, eur), bob.address(eur), bare);
      expect(hash, isNotEmpty);
      await bob.receive(eur);
      await bob.send(ana.receiveCode(eur), eur, 50);
      await expectLater(bob.send(ana.receiveCode(eur), eur, 10), throwsA(isA<PaymentRefused>()));
      await nano.fund(bob.main, BigInt.from(10).pow(28));
      await nano.rawSend(bob.main, bob.address(eur), centRaw);
      await bob.receive(eur);
      expect(await bob.balance(eur), 50);
      await bob.send(ana.receiveCode(eur), eur, 10);
      expect(await bob.balance(eur), 40);
    });
  });

  group('getting rich', () {
    // Mallory's currency account with real XNO in it: valid coins, no issuer behind them.
    Future<NanoWallet> richInXno() async {
      final k = keyOf(mallory, eur);
      await nano.fund(k, BigInt.from(10).pow(33));
      return k;
    }

    test('a tagged send from a stranger is worth nothing, small or huge', () async {
      final k = await richInXno();
      for (final cents in [1, 5000, 100000000]) {
        await nano.rawSend(k, ana.address(eur), mintRaw(cents, eur));
      }
      final got = await ana.receive(eur);
      expect((got.fake, got.real.length), (3, 0));
      expect(await ana.balance(eur), 0);
      expect(nano.heads[ana.address(eur)], isNull, reason: 'fakes must not enter the account');
    });

    test('even claimed by hand and passed on through friends, it stays worthless', () async {
      final k = await richInXno();
      final h = await nano.rawSend(k, bob.address(eur), mintRaw(5000, eur));
      await nano.rawReceive(keyOf(bob, eur), h);
      expect(await bob.balance(eur), 0);
      await nano.rawSend(keyOf(bob, eur), ana.address(eur), BigInt.from(5000) * centRaw + BigInt.from(978));
      expect((await ana.receive(eur)).fake, 1);
      expect(await ana.balance(eur), 0);
    });

    test('sending tagged money to yourself creates none', () async {
      final k = await richInXno();
      await nano.rawReceive(k, await nano.rawSend(k, k.account, mintRaw(5000, eur)));
      expect(await mallory.balance(eur), 0);
    });

    test('50 lei cannot be relabelled as 50 euro', () async {
      await give(mallory, ron, 5000);
      final k = keyOf(mallory, ron);
      await nano.rawSend(k, ana.address(eur), BigInt.from(5000) * centRaw + BigInt.from(978));
      expect((await ana.receive(eur)).fake, 1);
      expect(await ana.balance(eur), 0);
    });

    test('one real cent does not make a big payment real', () async {
      final k = await richInXno();
      await give(mallory, eur, 1);
      await nano.rawSend(k, ana.address(eur), mintRaw(5000, eur));
      expect((await ana.receive(eur)).fake, 1);
      expect(await mallory.balance(eur), 1);
    });

    test('the same money cannot be spent twice, even with plenty of XNO', () async {
      final k = await richInXno();
      await give(mallory, eur, 5000);
      await nano.rawSend(k, ana.address(eur), mintRaw(5000, eur));
      await nano.rawSend(k, bob.address(eur), mintRaw(5000, eur));
      await ana.receive(eur);
      expect((await bob.receive(eur)).fake, 1);
      expect(await ana.balance(eur) + await bob.balance(eur) + await mallory.balance(eur), 5000);
    });

    test('money arriving later does not make an earlier empty payment real', () async {
      final k = await richInXno();
      final early = await nano.rawSend(k, ana.address(eur), mintRaw(5000, eur));
      await give(mallory, eur, 5000);
      expect(await freshLedger().worthOf(eur, early, to: ana.address(eur)), 0);
    });

    test('a redemption is destroyed: fake ones are never offered for payout', () async {
      final k = await richInXno();
      await nano.rawSend(k, issuerKey.account, mintRaw(5000, eur));
      final r = await issuer.redemptions(eur);
      expect((r.real.length, r.fake), (0, 1));
    });

    test('random attack: total money never exceeds what was issued', () async {
      final people = [ana, bob, mallory];
      final keys = [for (final p in people) keyOf(p, eur)];
      for (final k in keys) {
        await nano.fund(k, BigInt.from(10).pow(32));
      }
      await give(mallory, eur, 700);
      var x = 12345;
      int rnd(int n) => (x = (x * 1103515245 + 12345) & 0x7fffffff) ~/ 7 % n;
      for (var i = 0; i < 120; i++) {
        final a = rnd(3), b = rnd(3);
        final h = await nano.rawSend(keys[a], keys[b].account, mintRaw(1 + rnd(900), eur));
        await nano.rawReceive(keys[b], h); // no app in the way: they accept everything
      }
      var total = 0;
      for (final p in people) {
        total += await p.balance(eur);
      }
      expect(total, 700);
    });
  });

  group('lying nodes', () {
    test('a real 0.01 cannot be inflated by lying about the block before it', () async {
      final h = await issuer.mint(ana.receiveCode(eur), 1);
      final before = nano.blocks[nano.blocks[h]!.previous]!;
      // The payment itself is genuine and signed; only the balance it is measured against is a lie.
      final lie = LyingNano(nano);
      lie.lies[before.hash] = LedgerBlock.parse({
        'type': 'state', 'account': before.account, 'previous': before.previous,
        'representative': before.representative, 'link': before.link, 'signature': before.signature,
        'balance': '${before.balance + BigInt.from(4999) * centRaw}',
      })!;
      expect(() => freshLedger(lie).worthOf(eur, h, to: ana.address(eur)), throwsA(isA<Unverifiable>()));
      expect(await freshLedger().worthOf(eur, h, to: ana.address(eur)), 1);
    });

    test('an invented issuer payment is caught by the signature', () async {
      final head = nano.blocks[nano.heads[issuerKey.account]]!;
      final forged = LedgerBlock.parse({
        ...mallory.main.signStateBlock(
            previous: head.hash, representative: head.representative,
            balance: head.balance - mintRaw(5000, eur), link: mallory.main.pubOf(ana.address(eur))),
        'account': issuerKey.account,
      })!;
      final lie = LyingNano(nano)..lies[forged.hash] = forged;
      expect(() => freshLedger(lie).worthOf(eur, forged.hash, to: ana.address(eur)),
          throwsA(isA<Unverifiable>()));
    });

    test('showing somebody richer’s account is caught', () async {
      await give(ana, eur, 5000);
      final lie = LyingNano(nano)..falseHeads[bob.address(eur)] = nano.heads[ana.address(eur)]!;
      final b = CurrencyWallet(bob.main, freshLedger(lie), nano.process);
      expect(() => b.balance(eur), throwsA(isA<Unverifiable>()));
    });

    test('an unsettled payment, or one only a single node vouches for, is not accepted yet', () async {
      final h = await issuer.mint(ana.receiveCode(eur), 5000);
      nano.unsettled.add(h);
      expect((await ana.receive(eur)).real.single.settled, false);
      expect(await ana.balance(eur), 0);
      nano.unsettled.clear();
      nano.votes = 1;
      await ana.receive(eur);
      expect(await ana.balance(eur), 0);
      nano.votes = 2;
      await ana.receive(eur);
      expect(await ana.balance(eur), 5000);
    });

    test('an endless history is refused, not followed', () async {
      final k = keyOf(mallory, eur);
      await nano.fund(k, BigInt.from(10).pow(32));
      for (var i = 0; i < 60; i++) {
        await nano.rawSend(k, bob.main.account, BigInt.one);
      }
      final h = await nano.rawSend(k, ana.address(eur), mintRaw(1, eur));
      nano.reads = 0;
      final l = CurrencyLedger(nano, issuerKey.account, maxBlocks: 20);
      await expectLater(l.worthOf(eur, h, to: ana.address(eur)), throwsA(isA<Unverifiable>()));
      expect(nano.reads, lessThanOrEqualTo(20));
    });
  });

  group('formats', () {
    test('typed amounts are exact or refused', () {
      expect([parseCents('50'), parseCents('12,5'), parseCents('0.01')], [5000, 1250, 1]);
      for (final bad in ['', '0', '-1', '1.234', '1e3', '1,000.00', ' ', 'x', '99999999999']) {
        expect(parseCents(bad), isNull, reason: bad);
      }
      expect(formatCents(5), '0.05');
    });

    test('payment codes round-trip; damaged ones are refused', () {
      final code = ana.receiveCode(eur);
      expect(parsePayCode(code)!.address, ana.address(eur));
      final last = code[code.length - 1] == '1' ? '3' : '1';
      expect(parsePayCode(code.substring(0, code.length - 1) + last), isNull);
      expect(parsePayCode(code.replaceFirst('978', '999')), isNull);
    });

    test('blocks with fields of the wrong length are refused', () {
      final j = ana.main.signStateBlock(
          previous: zeroHash, representative: ana.main.account, balance: BigInt.one, link: '2' * 64);
      expect(LedgerBlock.parse(j), isNotNull);
      expect(LedgerBlock.parse({...j, 'link': '2' * 62}), isNull);
      expect(LedgerBlock.parse({...j, 'balance': '-1'}), isNull);
      expect(LedgerBlock.parse({...j, 'type': 'send'}), isNull);
    });
  });

  test('works over real HTTP in the Nano node format, past a dead and a lying node', () async {
    String jsonOf(LedgerBlock b) => jsonEncode({
          'type': 'state', 'account': b.account, 'previous': b.previous,
          'representative': b.representative, 'balance': '${b.balance}', 'link': b.link,
          'signature': b.signature,
        });
    Future<HttpServer> node(bool liar) async {
      final s = await HttpServer.bind('127.0.0.1', 0);
      s.listen((q) async {
        final m = jsonDecode(await utf8.decodeStream(q)) as Map;
        Object out = {'error': 'Unknown command'};
        if (m['action'] == 'block_info') {
          final b = nano.blocks[m['hash']];
          final c = b == null ? null : jsonDecode(jsonOf(b)) as Map;
          if (liar) c?['balance'] = '7';
          out = c == null ? {'error': 'Block not found'} : {'confirmed': 'true', 'contents': c};
        } else if (m['action'] == 'account_info') {
          final f = nano.heads[m['account']];
          out = f == null ? {'error': 'Account not found'} : {'frontier': f};
        } else if (m['action'] == 'receivable') {
          final r = await nano.receivables('${m['account']}');
          out = {'blocks': r.isEmpty ? '' : {for (final e in r.entries) e.key: {'source': e.value}}};
        }
        q.response.write(jsonEncode(out));
        await q.response.close();
      });
      addTearDown(() => s.close(force: true));
      return s;
    }
    final liar = await node(true), good = await node(false);
    final src = RpcLedger(rpcs: [
      'http://127.0.0.1:1', 'http://127.0.0.1:${liar.port}', 'http://127.0.0.1:${good.port}',
    ]);
    final w = CurrencyWallet(ana.main, freshLedger(src), nano.process);
    expect(await w.balance(eur), 0);
    await issuer.mint(w.receiveCode(eur), 5000);
    await w.receive(eur);
    expect(await w.balance(eur), 5000);
    await w.send(bob.receiveCode(eur), eur, 1999);
    expect(await w.balance(eur), 3001);
    final down = RpcLedger(rpcs: ['http://127.0.0.1:1']);
    expect(() => down.frontier(ana.address(eur)), throwsA(isA<Unverifiable>()));
  });
}
