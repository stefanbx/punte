// THE EXCHANGE'S TILL. Runs on a server (bin/exchange.dart); the app never imports this file.
//
// IT CANNOT CREATE MONEY. It holds an ordinary wallet that the issuer has stocked. To everyone's app it is
// just another customer, so breaking into it yields what is in the till and nothing more. Never give it
// the issuer key; it refuses to start with it.
//
// ONE PAYMENT, ONE ANSWER. Every payment gets exactly one payout or one refund, through any crash:
//
//   decided   what we owe is on disk before we touch the money
//   signed    the exact signed payout is on disk before it is broadcast. After a crash we send that SAME
//             block again (one hash, so it can only count once). A new one is signed only when the ledger
//             proves the old one can never land.
//   done      independent nodes agree the payout is settled; one server saying "ok" is not enough
//
// A payment whose receive is already on our chain but is not in the journal was handled before the
// journal began, and is left alone. That is also why there must be only ONE server and ONE journal.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:nanodart/nanodart.dart' show NanoAccounts;
import 'currency.dart';
import 'exchange.dart';
import 'wallet.dart';

// ---- settings ---------------------------------------------------------------------------------------

final BigInt _micro = BigInt.from(1000000);

class ExchangeConfig {
  /// Value of one unit, in millionths of a tEUR. tEUR itself is always 1000000.
  final Map<int, int> rates;
  final int feeBps; // hundredths of a percent
  final int maxSwap, maxDay; // in tEUR cents
  final bool paused;
  ExchangeConfig(this.rates, {this.feeBps = 50, this.maxSwap = 10000, this.maxDay = 100000, this.paused = false}) {
    if (rates[978] != 1000000 || TestCurrency.all.any((c) => (rates[c.code] ?? 0) <= 0)) {
      throw const FormatException('every currency needs a rate above zero');
    }
    if (feeBps < 0 || feeBps >= 10000 || maxSwap <= 0 || maxDay <= 0) {
      throw const FormatException('fee or limits out of range');
    }
  }

  factory ExchangeConfig.fromJson(Map<String, dynamic> j) => ExchangeConfig(
      {for (final e in (j['rates'] as Map).entries) int.parse('${e.key}'): e.value as int},
      feeBps: j['fee_bps'] as int, maxSwap: j['max_swap'] as int, maxDay: j['max_day'] as int,
      paused: j['paused'] as bool);

  Map<String, dynamic> toJson() => {
        'rates': {for (final e in rates.entries) '${e.key}': e.value},
        'fee_bps': feeBps, 'max_swap': maxSwap, 'max_day': maxDay, 'paused': paused,
      };

  ExchangeConfig copy({Map<int, int>? rates, bool? paused}) => ExchangeConfig(rates ?? this.rates,
      feeBps: feeBps, maxSwap: maxSwap, maxDay: maxDay, paused: paused ?? this.paused);

  /// What [cents] buys. Always rounded down, so no chain of swaps can round its way to a profit.
  int convert(int cents, TestCurrency from, TestCurrency to) =>
      (BigInt.from(cents) * BigInt.from(rates[from.code]!) * BigInt.from(10000 - feeBps) ~/
              (BigInt.from(rates[to.code]!) * BigInt.from(10000)))
          .toInt();

  /// Value in tEUR cents, rounded up: used against the limits.
  int valueOf(int cents, TestCurrency c) =>
      ((BigInt.from(cents) * BigInt.from(rates[c.code]!) + _micro - BigInt.one) ~/ _micro).toInt();
}

// ---- journal ----------------------------------------------------------------------------------------

class Swap {
  final String payment, payer;
  final int from, cents, at; // at: unix seconds
  bool refund;
  int to, get, value;
  String payout;
  String? reason;
  String state = 'decided'; // decided | signed | done
  Map<String, dynamic>? block;
  String? hash;
  Swap(this.payment, this.payer, this.from, this.cents, this.at,
      {required this.refund, required this.to, required this.get, required this.value, required this.payout,
      this.reason});

  void makeRefund(String why) {
    refund = true;
    to = from;
    get = cents;
    value = 0;
    payout = payer;
    reason = why;
  }

  Map<String, dynamic> toJson() => {
        'payment': payment, 'payer': payer, 'from': from, 'cents': cents, 'at': at, 'refund': refund,
        'to': to, 'get': get, 'value': value, 'payout': payout, 'reason': reason, 'state': state,
        'block': block, 'hash': hash,
      };

  static Swap fromJson(Map<String, dynamic> j) => Swap(j['payment'], j['payer'], j['from'], j['cents'], j['at'],
      refund: j['refund'], to: j['to'], get: j['get'], value: j['value'], payout: j['payout'],
      reason: j['reason'])
    ..state = j['state']
    ..block = (j['block'] as Map?)?.cast<String, dynamic>()
    ..hash = j['hash'];
}

/// Append-only file, one JSON line per change, flushed to disk before [save] returns.
class Journal {
  final File file;
  final Map<String, Swap> swaps = {};
  final RandomAccessFile _f;

  Journal._(this.file, this._f);

  static Journal open(File file) {
    if (!file.existsSync()) throw StateError('no journal at ${file.path}');
    final f = file.openSync(mode: FileMode.append);
    try {
      f.lockSync(FileLock.exclusive); // a second server on this disk must not start
    } catch (_) {
      f.closeSync();
      throw StateError('another exchange is already using ${file.path}');
    }
    final j = Journal._(file, f);
    // Read through the locked handle: opening the file a second time and closing it would drop the lock.
    f.setPositionSync(0);
    final bytes = f.readSync(f.lengthSync());
    // A crash can cut the last line short. That change never took effect, so drop it.
    final end = bytes.lastIndexOf(10) + 1;
    if (end < bytes.length) f.truncateSync(end);
    f.setPositionSync(end);
    for (final line in utf8.decode(bytes.sublist(0, end)).split('\n')) {
      if (line.isEmpty) continue;
      final s = Swap.fromJson(jsonDecode(line) as Map<String, dynamic>); // damage elsewhere must stop us
      j.swaps[s.payment] = s;
    }
    return j;
  }

  void save(Swap s) {
    _f.writeStringSync('${jsonEncode(s.toJson())}\n');
    _f.flushSync();
    swaps[s.payment] = s;
  }

  void close() => _f.closeSync();
}

// ---- the exchange -----------------------------------------------------------------------------------

class _Offer {
  final int to, cents, get, value;
  final String payout;
  final DateTime until;
  _Offer(this.to, this.cents, this.get, this.value, this.payout, this.until);
}

class Exchange {
  static const quoteLife = Duration(seconds: 30);
  static const _grace = Duration(seconds: 15); // time for a payment made in the last second to reach us
  static const _maxOffers = 10000;

  final CurrencyWallet till;
  final Journal journal;
  final ExchangeConfig Function() config; // read fresh each time, so pausing works at once
  final DateTime Function() now;
  final void Function(String) log;

  Exchange(this.till, this.journal, this.config, {DateTime Function()? now, void Function(String)? log})
      : now = now ?? DateTime.now,
        log = log ?? ((_) {}) {
    if (till.main.account == till.ledger.issuer) {
      throw ArgumentError('the exchange must never hold the issuer key');
    }
  }

  // Quotes live in memory: after a restart a payment finds none and is refunded, which is always safe.
  final Map<String, _Offer> _offers = {}; // "from:payer"
  final Map<String, _Offer?> _bound = {}; // payment -> the offer it took when first seen
  final Map<int, int> _stock = {};

  int get _nowS => now().millisecondsSinceEpoch ~/ 1000;

  int _usedToday() => journal.swaps.values
      .where((s) => !s.refund && s.at > _nowS - 86400)
      .fold(0, (a, s) => a + s.value);

  Map<String, dynamic> quote(Map<String, dynamic> q) {
    Never no(String why) => throw ExchangeError(why);
    final cfg = config();
    if (cfg.paused) no('The exchange is closed right now.');
    final f = q['from'], t = q['to'], cents = q['cents'], payer = q['payer'], payout = q['payout'];
    final ts = q['ts'], sig = q['sig'];
    if (f is! int || t is! int || cents is! int || payer is! String || payout is! String || ts is! int ||
        sig is! String) {
      no('Bad request.');
    }
    final from = TestCurrency.byCode(f), to = TestCurrency.byCode(t);
    if (from == null || to == null || f == t) no('Choose two different currencies.');
    if (cents <= 0 || cents > maxCents) no('Enter an amount.');
    if (!validAddress(payer) || !validAddress(payout)) no('Bad address.');
    if ([payer, payout].any((a) => a == till.ledger.issuer || TestCurrency.all.any((c) => till.address(c) == a))) {
      no('Bad address.');
    }
    final value = cfg.valueOf(cents, from);
    if (value > cfg.maxSwap) no('The most you can exchange at once is worth ${formatCents(cfg.maxSwap)} tEUR.');
    final get = cfg.convert(cents, from, to);
    if (get <= 0) no('That amount is too small to exchange.');
    if ((_stock[t] ?? 0) < get) no('The exchange does not have enough ${to.symbol} right now.');
    if (_usedToday() + value > cfg.maxDay) no('The exchange has reached its limit for today.');
    if ((ts - _nowS).abs() > 300) no('Your phone’s clock is wrong.');
    final msg = quoteMsg(till.main, f, t, cents, payer, payout, ts);
    if (!NanoWallet.verifySig(NanoAccounts.extractPublicKey(payer), msg, sig)) no('Bad signature.');

    _offers.removeWhere((_, o) => now().isAfter(o.until.add(_grace)));
    final key = '$f:$payer';
    if (_offers.length >= _maxOffers && !_offers.containsKey(key)) no('The exchange is too busy.');
    _offers[key] = _Offer(t, cents, get, value, payout, now().add(quoteLife));
    return {
      'ok': true, 'get': get, 'valid_for': quoteLife.inSeconds, 'deposit': till.receiveCode(from),
    };
  }

  Map<String, dynamic> status(String payment) {
    final s = journal.swaps[payment];
    if (s == null) return {'ok': true, 'state': 'waiting'};
    if (s.state != 'done') return {'ok': true, 'state': 'paying'};
    return {'ok': true, 'state': s.refund ? 'refunded' : 'paid', 'reason': s.reason, 'hash': s.hash};
  }

  Future<void> _busy = Future.value();
  Future<void> _one(Future<void> Function() op) {
    final r = _busy.then((_) => op());
    _busy = r.then((_) {}, onError: (_) {});
    return r;
  }

  /// A payer says "I just paid". Looked at only if it takes up an open offer, so strangers can't make us work.
  Future<void> hint(int from, String payment) => _one(() async {
        final c = TestCurrency.byCode(from);
        if (c == null || config().paused || journal.swaps.containsKey(payment)) return;
        final b = await till.ledger.src.block(payment);
        if (b == null || !_offers.containsKey('$from:${b.account}')) return;
        final p = await till.inspect(c, payment);
        if (p != null && p.cents > 0) _see(c, p);
        await _round(extra: {if (p != null && p.cents > 0) from: p});
      });

  Future<void> tick() => _one(_round);

  /// Ties a payment to the offer it answers, the first time we see it. One offer serves one payment.
  void _see(TestCurrency c, IncomingPayment p) {
    if (_bound.containsKey(p.hash)) return;
    final key = '${c.code}:${p.from}';
    final o = _offers[key];
    final good = o != null && o.cents == p.cents && !now().isAfter(o.until.add(_grace));
    if (good) _offers.remove(key);
    _bound[p.hash] = good ? o : null;
  }

  Future<void> _round({Map<int, IncomingPayment> extra = const {}}) async {
    if (config().paused) return; // paused = sign nothing at all
    final stuck = <int>{}; // currencies whose last payout is still in the air: build nothing on top
    for (final s in journal.swaps.values.where((s) => s.state == 'signed').toList()) {
      try {
        await _resolve(s);
      } catch (e) {
        log('payout ${s.hash}: $e');
      }
      if (s.state == 'signed') stuck.add(s.to);
    }
    for (final c in TestCurrency.all) {
      if (stuck.contains(c.code)) continue;
      try {
        final seen = {
          for (final p in (await till.incoming(c)).real) p.hash: p,
          ?extra[c.code]?.hash: ?extra[c.code],
        };
        for (final p in seen.values) {
          await _take(c, p);
        }
        _stock[c.code] = await till.balance(c);
      } catch (e) {
        _stock.remove(c.code);
        log('${c.symbol}: $e');
      }
    }
    for (final s in journal.swaps.values.where((s) => s.state == 'decided').toList()) {
      if (stuck.contains(s.to) || stuck.contains(s.from)) continue;
      try {
        await _settle(s);
      } catch (e) {
        log('payment ${s.payment}: $e');
      }
      if (s.state == 'signed') stuck.add(s.to);
    }
  }

  Future<void> _take(TestCurrency c, IncomingPayment p) async {
    if (p.from == till.ledger.issuer) {
      if (p.settled) await till.accept(c, p); // stock
      return;
    }
    if (journal.swaps.containsKey(p.hash)) return;
    _see(c, p);
    if (!p.settled) return;
    if (await till.hasReceived(c, p.hash)) return; // handled before this journal began
    final o = _bound.remove(p.hash);
    final s = Swap(p.hash, p.from, c.code, p.cents, _nowS,
        refund: false, to: o?.to ?? c.code, get: o?.get ?? p.cents, value: o?.value ?? 0,
        payout: o?.payout ?? p.from);
    if (o == null) {
      s.makeRefund('No open quote matched this payment.');
    } else if (_usedToday() + s.value > config().maxDay) {
      s.makeRefund('The exchange reached its limit for today.');
    }
    journal.save(s);
  }

  Future<void> _settle(Swap s) async {
    final from = TestCurrency.byCode(s.from)!;
    if (!await till.hasReceived(from, s.payment)) {
      final p = await till.inspect(from, s.payment);
      if (p == null || p.cents != s.cents) throw Unverifiable('the payment no longer checks out');
      await till.accept(from, p);
    }
    if (!s.refund && await till.balance(TestCurrency.byCode(s.to)!) < s.get) {
      s.makeRefund('The exchange ran out of ${TestCurrency.byCode(s.to)!.symbol}.');
      journal.save(s);
    }
    await till.payTo(TestCurrency.byCode(s.to)!, s.payout, s.get, onSigned: (block, hash) async {
      s
        ..state = 'signed'
        ..block = block
        ..hash = hash;
      journal.save(s);
    }); // stays "signed" until a later round sees it settled
  }

  Future<void> _resolve(Swap s) async {
    final c = TestCurrency.byCode(s.to)!;
    switch (await till.fate(c, s.block!)) {
      case Fate.landed:
        if (await till.ledger.settled(s.hash!)) _done(s);
      case Fate.waiting:
        await till.rebroadcast(c, s.block!);
      case Fate.dead:
        s
          ..state = 'decided'
          ..block = null
          ..hash = null;
        journal.save(s);
    }
  }

  void _done(Swap s) {
    s.state = 'done';
    journal.save(s);
    log('${s.refund ? 'refunded' : 'paid'} ${formatCents(s.get)} ${TestCurrency.byCode(s.to)!.symbol}');
  }

  Map<int, int> get stock => Map.of(_stock);
}

// ---- HTTP -------------------------------------------------------------------------------------------

class ExchangeHttp {
  final Exchange? Function() exchange; // null until set up
  final bool behindFly;
  ExchangeHttp(this.exchange, {this.behindFly = false});

  static const _perMinute = 60; // a waiting app asks for its status every 2 seconds
  final Map<String, int> _hits = {};
  int _minute = 0;

  bool _tooMany(HttpRequest q) {
    final m = DateTime.now().millisecondsSinceEpoch ~/ 60000;
    if (m != _minute) {
      _minute = m;
      _hits.clear();
    }
    // Fly sets this header itself; anywhere else a caller could write what they like in it
    final ip = (behindFly ? q.headers.value('fly-client-ip') : null) ??
        q.connectionInfo?.remoteAddress.address ?? '?';
    return (_hits[ip] = (_hits[ip] ?? 0) + 1) > _perMinute;
  }

  Future<void> handle(HttpRequest q) async {
    var code = 200;
    Map<String, dynamic> out;
    try {
      final x = exchange();
      if (q.uri.path == '/health') {
        out = {'ok': true, 'ready': x != null};
      } else if (_tooMany(q)) {
        code = 429;
        out = {'ok': false, 'error': 'Too many requests. Wait a minute.'};
      } else if (x == null) {
        code = 503;
        out = {'ok': false, 'error': 'The exchange is not set up yet.'};
      } else if (q.method != 'POST') {
        code = 405;
        out = {'ok': false, 'error': 'POST only'};
      } else {
        final body = <int>[];
        await for (final part in q.timeout(const Duration(seconds: 10))) {
          body.addAll(part);
          if (body.length > 4096) throw const FormatException('too big');
        }
        final j = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
        switch (q.uri.path) {
          case '/quote':
            out = x.quote(j);
          case '/status':
            out = x.status('${j['payment']}');
          case '/paid':
            final h = '${j['payment']}', f = j['from'];
            if (f is int && RegExp(r'^[0-9A-F]{64}$').hasMatch(h)) {
              unawaited(x.hint(f, h).catchError((Object e) => x.log('hint: $e')));
            }
            out = {'ok': true};
          default:
            code = 404;
            out = {'ok': false, 'error': 'not found'};
        }
      }
    } on ExchangeError catch (e) {
      out = {'ok': false, 'error': e.why};
    } catch (_) {
      code = 400;
      out = {'ok': false, 'error': 'Bad request.'};
    }
    try {
      q.response
        ..statusCode = code
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(out));
      await q.response.close();
    } catch (_) {
      // the caller hung up
    }
  }
}

String randomSeed() {
  final r = Random.secure();
  return List.generate(32, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}
